//
//  ShardedMetadataStorage.swift
//  BurinCore
//
//  Default MetadataStorageBackend: persists directory metadata through Harn's
//  namespace-sharded metadata store under the Harn state root.
//

import BurinHostCoreBindings
import CSQLite
import Foundation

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

    /// Another program holds one of the files, or changed it after this save read it. Worth another try.
    static func isInUse(_ error: Error) -> Bool {
        if error is FileChangedMeanwhile { return true }
        guard case .unavailable(let code)? = error as? FileTransactionError else { return false }
        return code & 0xFF == SQLITE_BUSY
    }

    private struct FileChangedMeanwhile: Error {}

    /// One namespace's new file, written beside the current one.
    private struct PreparedShard {
        let url: URL
        let prepared: URL
        let before: Data?
    }

    /// Writes what changed in `store` since it was read, into all namespaces or into none.
    ///
    /// The new files are merged and written before any lock is taken. With all locks held, the save only checks
    /// that no file changed meanwhile, and swaps them in.
    public func save(_ store: DirectoryMetadataStore, to projectRoot: String) throws {
        _ = prepareDefaultHarnStateDirectory(projectRoot: projectRoot)
        let metaDir = URL(fileURLWithPath: Self.metadataDir(projectRoot: projectRoot))
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)

        var shards: [PreparedShard] = []
        defer {
            for shard in shards { try? FileManager.default.removeItem(at: shard.prepared) }
        }
        let singleFile = URL(fileURLWithPath: Self.singleFilePath(projectRoot: projectRoot))
        let hasSingleFile = FileManager.default.fileExists(atPath: singleFile.path)
        // A missing file is filled from the old single file. Without one it gets only what changed here.
        let all = hasSingleFile ? namespaceEntries(for: store) : [:]
        let changes = changedFields(in: store)
        for namespace in Set(all.keys).union(changes.keys).sorted() {
            let url = metaDir
                .appendingPathComponent(Self.namespacePathComponent(namespace))
                .appendingPathComponent(Self.namespaceEntriesFile)
            let before = FileManager.default.contents(atPath: url.path)
            guard before == nil || changes[namespace] != nil else { continue }
            let existing = try before.map { try decodeShard($0, namespace: namespace) }
            var entries = existing?.entries ?? all[namespace] ?? [:]
            for (directory, change) in changes[namespace] ?? [:] {
                var fields = entries[directory] ?? [:]
                for key in change.removed { fields.removeValue(forKey: key) }
                fields.merge(change.set) { _, new in new }
                entries[directory] = fields.isEmpty ? nil : fields
            }
            let data = try encoder.encode(HarnNamespaceShard(
                namespace: namespace, generatedAt: Date(), entries: entries, files: existing?.files
            ))
            shards.append(try prepare(data, for: url, replacing: before))
        }

        try withLocks(on: ArraySlice((hasSingleFile ? [singleFile] : []) + shards.map(\.url))) {
            for shard in shards where FileManager.default.contents(atPath: shard.url.path) != shard.before {
                throw FileChangedMeanwhile()
            }
            for shard in shards { try Self.swapIn(shard.prepared, for: shard.url) }
            if hasSingleFile { try? FileManager.default.removeItem(at: singleFile) }
        }
        TemplateLibrary.ensureBurinGitignore(projectRoot: projectRoot)
    }

    /// The callers' order is always the same, so two saves can't wait for each other.
    private func withLocks(on files: ArraySlice<URL>, _ operation: () throws -> Void) throws {
        guard let first = files.first else { return try operation() }
        try FileTransaction(
            resourceURL: first, permissions: .inherited, waitMilliseconds: Self.transactionWaitMilliseconds
        ).withLock { try withLocks(on: files.dropFirst(), operation) }
    }

    private func prepare(_ data: Data, for url: URL, replacing before: Data?) throws -> PreparedShard {
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let prepared = folder.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: prepared, options: .withoutOverwriting)
            if before != nil, let mode = try manager.attributesOfItem(atPath: url.path)[.posixPermissions] {
                try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: prepared.path)
            }
            // Otherwise a power cut after the swap could leave a file without its contents.
            let handle = try FileHandle(forWritingTo: prepared)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch {
            try? manager.removeItem(at: prepared)
            throw error
        }
        return PreparedShard(url: url, prepared: prepared, before: before)
    }

    private static func swapIn(_ prepared: URL, for url: URL) throws {
        #if os(Windows)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: prepared)
        } else {
            try FileManager.default.moveItem(at: prepared, to: url)
        }
        #else
        guard rename(prepared.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        #endif
    }

    private struct FieldChanges {
        var set: [String: MetadataValue]
        var removed: Set<String>
    }

    /// What `store` changed since it was read, by namespace and directory. A directory that is gone from `store`
    /// is not a change: another program may still learn about it.
    private func changedFields(in store: DirectoryMetadataStore) -> [String: [String: FieldChanges]] {
        var changes: [String: [String: FieldChanges]] = [:]
        for (directory, metadata) in store.entries {
            let now = diskNamespaces(for: metadata)
            let saved = store.savedEntries[directory].map(diskNamespaces(for:)) ?? [:]
            for namespace in Set(now.keys).union(saved.keys) {
                let fields = now[namespace] ?? [:], old = saved[namespace] ?? [:]
                guard fields != old else { continue }
                changes[namespace, default: [:]][directory] = FieldChanges(
                    set: fields.filter { old[$0.key] != $0.value },
                    removed: Set(old.keys).subtracting(fields.keys)
                )
            }
        }
        return changes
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
        merged.markSaved(merged.entries)
        return merged.entries.isEmpty ? nil : merged
    }

    private static let namespaceEntriesFile = "entries.json"

    private func decodeShard(_ data: Data, namespace: String) throws -> HarnNamespaceShard {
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
