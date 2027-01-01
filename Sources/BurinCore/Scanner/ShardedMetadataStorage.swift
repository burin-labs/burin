//
//  ShardedMetadataStorage.swift
//  BurinCore
//
//  Default MetadataStorageBackend: persists directory metadata through Harn's
//  namespace-sharded metadata store under the Harn state root.
//

import Foundation
import BurinHostCoreBindings

/// Default backend: stores metadata using Harn's namespace-sharded layout.
///
/// On disk, Harn owns the schema:
/// `.harn/metadata/<namespace>/entries.json`, with directory entries grouped
/// under `entries`. Swift keeps the older directory-centric in-memory shape as
/// an adapter around that Harn-owned store.
public struct ShardedMetadataStorage: MetadataStorageBackend {
    /// Host calls are synchronous today, so SQLite lock admission is capped at
    /// 12 ms. Secret stores use a separate 120-second custody posture through
    /// the same transaction type.
    private static let transactionWaitMilliseconds: Int32 = 12

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        // Handle both ISO8601 strings and Unix timestamp numbers (Harn VM compat)
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                let formatter = ISO8601DateFormatter()
                if let date = formatter.date(from: str) { return date }
                // Fallback: try parsing as numeric string
                if let secs = Double(str) {
                    return Date(timeIntervalSince1970: secs)
                }
            }
            if let secs = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: secs)
            }
            if let secs = try? container.decode(Int.self) {
                return Date(timeIntervalSince1970: Double(secs))
            }
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Expected ISO8601 date string or Unix timestamp"
            ))
        }
        return d
    }()

    public init() {}

    private static func metadataDir(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?.metadataRoot
            ?? (projectRoot as NSString).appendingPathComponent(".harn/metadata")
    }

    private static func singleFilePath(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?
            .statePath(DirectoryMetadataStore.fileName)
            ?? (projectRoot as NSString).appendingPathComponent(".harn/\(DirectoryMetadataStore.fileName)")
    }

    /// Names the path rules the saved text belongs to. Preparing the state folder
    /// discards text that was saved under other rules (`saved_text.rs`).
    static func savedTextRules(projectRoot: String) -> Data? {
        guard metadataStorageExists(projectRoot: projectRoot)
            || FileManager.default.fileExists(atPath: ScanResultCache.persistedPath(projectRoot: projectRoot))
        else { return nil }
        let state = prepareDefaultHarnStateDirectory(projectRoot: projectRoot)
        return FileManager.default.contents(atPath: (state as NSString).appendingPathComponent("saved-text-rules"))
    }

    static func metadataStorageExists(projectRoot: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: metadataDir(projectRoot: projectRoot))
            || fm.fileExists(atPath: singleFilePath(projectRoot: projectRoot))
    }

    public func save(_ store: DirectoryMetadataStore, to projectRoot: String) throws {
        _ = prepareDefaultHarnStateDirectory(projectRoot: projectRoot)
        let metaDir = Self.metadataDir(projectRoot: projectRoot)
        try FileManager.default.createDirectory(atPath: metaDir, withIntermediateDirectories: true)

        let directoryEntries = namespaceEntries(for: store)
        for namespace in directoryEntries.keys.sorted() {
            let namespaceDir = (metaDir as NSString)
                .appendingPathComponent(Self.namespacePathComponent(namespace))
            let path = (namespaceDir as NSString).appendingPathComponent(Self.namespaceEntriesFile)
            let transaction = FileTransaction(
                resourceURL: URL(fileURLWithPath: path),
                permissions: .inherited,
                waitMilliseconds: Self.transactionWaitMilliseconds
            )
            try transaction.withLock {
                let existing = try loadNamespaceShard(path: path, namespace: namespace)
                var entries = existing?.entries ?? [:]
                for (directory, fields) in directoryEntries[namespace] ?? [:] {
                    entries[directory] = fields
                }
                let shard = HarnNamespaceShard(
                    namespace: namespace,
                    generatedAt: Date(),
                    entries: entries,
                    files: existing?.files
                )
                try FileManager.default.createDirectory(
                    atPath: namespaceDir,
                    withIntermediateDirectories: true
                )
                let data = try encoder.encode(shard)
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
        }

        let singleFilePath = Self.singleFilePath(projectRoot: projectRoot)
        if FileManager.default.fileExists(atPath: singleFilePath) {
            let transaction = FileTransaction(
                resourceURL: URL(fileURLWithPath: singleFilePath),
                permissions: .inherited,
                waitMilliseconds: Self.transactionWaitMilliseconds
            )
            try transaction.withLock {
                try? FileManager.default.removeItem(atPath: singleFilePath)
            }
        }
        TemplateLibrary.ensureBurinGitignore(projectRoot: projectRoot)
    }

    public func load(from projectRoot: String) -> DirectoryMetadataStore? {
        let metaDir = Self.metadataDir(projectRoot: projectRoot)
        if FileManager.default.fileExists(atPath: metaDir) {
            return loadAllShards(from: metaDir)
        }
        let singleFilePath = Self.singleFilePath(projectRoot: projectRoot)
        if let data = FileManager.default.contents(atPath: singleFilePath) {
            return try? decoder.decode(DirectoryMetadataStore.self, from: data)
        }
        return nil
    }

    public func loadShard(for directory: String, from projectRoot: String) -> DirectoryMetadataStore? {
        guard let all = load(from: projectRoot) else { return nil }
        let normalized = directory.isEmpty ? "." : directory
        var shard = DirectoryMetadataStore()
        for key in ["", ".", normalized] where all.entries[key] != nil {
            shard.entries[key] = all.entries[key]
        }
        return shard.entries.isEmpty ? nil : shard
    }

    public func invalidate(directory: String, in projectRoot: String) {}

    private func loadAllShards(from metaDir: String) -> DirectoryMetadataStore? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: metaDir) else {
            return nil
        }
        var merged = DirectoryMetadataStore()
        var latestGeneratedAt: Date?
        for item in files.sorted() {
            let path = (metaDir as NSString).appendingPathComponent(item)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                continue
            }
            let entriesPath = (path as NSString).appendingPathComponent(Self.namespaceEntriesFile)
            guard let data = FileManager.default.contents(atPath: entriesPath),
                  let shard = try? decoder.decode(HarnNamespaceShard.self, from: data) else {
                continue
            }

            if latestGeneratedAt.map({ shard.generatedAt > $0 }) ?? true {
                latestGeneratedAt = shard.generatedAt
            }
            for (dir, fields) in shard.entries {
                var metadata = merged.entries[dir] ?? DirectoryMetadata()
                metadata.setNamespace(shard.namespace, fields)
                liftClassificationFields(into: &metadata, from: fields, namespace: shard.namespace)
                merged.entries[dir] = metadata
            }
        }
        if let latestGeneratedAt {
            merged.generatedAt = latestGeneratedAt
        }
        return merged.entries.isEmpty ? nil : merged
    }

    private static let namespaceEntriesFile = "entries.json"

    private func loadNamespaceShard(path: String, namespace: String) throws -> HarnNamespaceShard? {
        guard let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        let shard = try decoder.decode(HarnNamespaceShard.self, from: data)
        guard shard.namespace == namespace else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return shard
    }

    private struct HarnNamespaceShard: Codable {
        var version: Int = 1
        let namespace: String
        var backend: String = "filesystem"
        let generatedAt: Date
        let entries: [String: [String: MetadataValue]]
        let files: [String: [String: MetadataValue]]?

        init(
            namespace: String,
            generatedAt: Date,
            entries: [String: [String: MetadataValue]],
            files: [String: [String: MetadataValue]]?
        ) {
            self.namespace = namespace
            self.generatedAt = generatedAt
            self.entries = entries
            self.files = files
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self.namespace = try container.decode(String.self, forKey: .namespace)
            self.backend = try container.decodeIfPresent(String.self, forKey: .backend) ?? "filesystem"
            self.generatedAt = try container.decodeIfPresent(Date.self, forKey: .generatedAt) ?? Date()
            self.entries = try container.decodeIfPresent(
                [String: [String: MetadataValue]].self,
                forKey: .entries
            ) ?? [:]
            self.files = try container.decodeIfPresent(
                [String: [String: MetadataValue]].self,
                forKey: .files
            )
        }
    }

    private func namespaceEntries(
        for store: DirectoryMetadataStore
    ) -> [String: [String: [String: MetadataValue]]] {
        var grouped: [String: [String: [String: MetadataValue]]] = [:]
        for (dir, metadata) in store.entries {
            for (namespace, fields) in diskNamespaces(for: metadata) where !fields.isEmpty {
                grouped[namespace, default: [:]][dir] = fields
            }
        }
        return grouped
    }

    private func diskNamespaces(for metadata: DirectoryMetadata) -> [String: [String: MetadataValue]] {
        var namespaces = metadata.namespaces
        var classification = namespaces[MetadataNamespace.classification] ?? [:]
        if let structureHash = metadata.structureHash {
            classification["structureHash"] = .string(structureHash)
        }
        if let contentHash = metadata.contentHash {
            classification["contentHash"] = .string(contentHash)
        }
        if let enrichedAt = metadata.enrichedAt {
            classification["enrichedAt"] = .string(iso8601Formatter().string(from: enrichedAt))
        }
        if classification.isEmpty {
            namespaces.removeValue(forKey: MetadataNamespace.classification)
        } else {
            namespaces[MetadataNamespace.classification] = classification
        }
        return namespaces
    }

    private func liftClassificationFields(
        into metadata: inout DirectoryMetadata,
        from fields: [String: MetadataValue],
        namespace: String
    ) {
        guard namespace == MetadataNamespace.classification else { return }
        metadata.structureHash = fields["structureHash"]?.stringValue ?? metadata.structureHash
        metadata.contentHash = fields["contentHash"]?.stringValue ?? metadata.contentHash
        if let value = fields["enrichedAt"] {
            metadata.enrichedAt = dateValue(from: value) ?? metadata.enrichedAt
        }
    }

    private func dateValue(from value: MetadataValue) -> Date? {
        if let string = value.stringValue {
            if let date = iso8601Formatter().date(from: string) {
                return date
            }
            if let seconds = Double(string) {
                return Date(timeIntervalSince1970: seconds)
            }
        }
        if let seconds = value.doubleValue {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    private func iso8601Formatter() -> ISO8601DateFormatter {
        ISO8601DateFormatter()
    }

    private static func namespacePathComponent(_ namespace: String) -> String {
        var result = ""
        for scalar in namespace.unicodeScalars {
            switch scalar.value {
            case 48...57, 65...90, 97...122:
                result.unicodeScalars.append(scalar)
            case 45, 46, 95:
                result.unicodeScalars.append(scalar)
            default:
                result += String(format: "_%02X", scalar.value)
            }
        }
        if result.isEmpty || result == "." || result == ".." {
            return "_"
        }
        return result
    }
}
