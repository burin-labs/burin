//
//  DirectoryMetadataStore.swift
//  BurinCore
//
//  Hierarchical store of per-directory metadata. Resolution walks from
//  root to target, merging overrides at each level. Construction (build
//  from ScanResult) lives in DirectoryMetadataStore+Build.swift.
//

import Foundation

public struct DirectoryMetadataStore: Codable, Sendable {
    public static let currentVersion = 2
    public static let currentEnrichmentContractVersion = 3
    public static let fileName = "directory-metadata.json"

    public var version: Int
    public var generatedAt: Date
    public var entries: [String: DirectoryMetadata]
    /// The entries as they were last read from disk or saved. A save writes only what differs from them, so it
    /// leaves alone what another program saved meanwhile.
    private(set) var savedEntries: [String: DirectoryMetadata] = [:]

    private enum CodingKeys: String, CodingKey {
        case version, generatedAt, entries
    }

    mutating func markSaved(_ entries: [String: DirectoryMetadata]) {
        savedEntries = entries
    }

    public init() {
        self.version = Self.currentVersion
        self.generatedAt = Date()
        self.entries = [:]
    }

    // MARK: - Resolution

    /// Resolve metadata for a directory by walking from root to target,
    /// merging overrides at each level. Returns a fully-resolved metadata
    /// with all inherited fields filled in.
    public func resolve(directory: String) -> DirectoryMetadata {
        var result = DirectoryMetadata()

        // Merge both root spellings when present. Some namespaces are persisted on
        // "" while others are persisted on ".", and preferring one drops data.
        if let emptyRoot = entries[""] {
            result.merge(from: emptyRoot)
        }
        if let dotRoot = entries["."] {
            result.merge(from: dotRoot)
        }

        // Walk each path component, accumulating overrides
        let components = directory.components(separatedBy: "/")
            .filter { !$0.isEmpty && $0 != "." }
        var current = ""
        for component in components {
            current = current.isEmpty ? component : current + "/" + component
            if let meta = entries[current] {
                result.merge(from: meta)
            }
        }

        return result
    }

    public func effectiveReadyState() -> String {
        let explicitState = resolve(directory: "")
            .get(MetadataNamespace.classification, "readyState")?.stringValue ?? ""
        let contractVersion = enrichmentContractVersion
        let expectsCurrentContract = explicitState == "skilled"
            || explicitState == "enriched"
            || explicitState == "ready_with_gaps"
        if expectsCurrentContract && contractVersion < Self.currentEnrichmentContractVersion {
            return "scanned"
        }
        if hasEnrichmentFailures {
            if explicitState == "blocked" {
                return explicitState
            }
            if explicitState == "skilled" || explicitState == "enriched"
                || explicitState == "ready_with_gaps" {
                return "ready_with_gaps"
            }
            if hasTier2EnrichmentData {
                return "ready_with_gaps"
            }
        }
        if explicitState == "skilled" || explicitState == "enriched" {
            return explicitState
        }
        if hasTier2EnrichmentData {
            return "enriched"
        }
        if !entries.isEmpty {
            return explicitState.isEmpty ? "scanned" : explicitState
        }
        return explicitState.isEmpty ? "unknown" : explicitState
    }

    public var enrichmentContractVersion: Int {
        resolve(directory: "")
            .get(MetadataNamespace.classification, "enrichmentContractVersion")?.intValue ?? 0
    }

    public var enrichmentFailureDirectories: [String] {
        entries.compactMap { dir, meta in
            let failedByClassification = meta.get(MetadataNamespace.classification, "enrichmentFailed")?.boolValue == true
            let failedByStatus = meta.get(MetadataNamespace.enrichment, "lastStatus")?.stringValue == "failed"
            guard failedByClassification || failedByStatus else {
                return nil
            }
            return dir
        }.sorted()
    }

    public var hasEnrichmentFailures: Bool {
        if !enrichmentFailureDirectories.isEmpty {
            return true
        }
        let rootFailureCount = resolve(directory: "")
            .get(MetadataNamespace.classification, "enrichmentFailureCount")?.intValue ?? 0
        return rootFailureCount > 0
    }

    public var enrichmentFailureCount: Int {
        let rootFailureCount = resolve(directory: "")
            .get(MetadataNamespace.classification, "enrichmentFailureCount")?.intValue ?? 0
        return max(enrichmentFailureDirectories.count, rootFailureCount)
    }

    public var hasTier2EnrichmentData: Bool {
        entries.values.contains { meta in
            meta.enrichedAt != nil
                || meta.get(MetadataNamespace.codebase, "codePatterns") != nil
                || meta.get(MetadataNamespace.codebase, "antiPatterns") != nil
                || meta.get(MetadataNamespace.codebase, "fileCreationPattern") != nil
                || meta.get(MetadataNamespace.facts, "internalModulePaths") != nil
                || meta.get(MetadataNamespace.test, "framework") != nil
                || meta.get(MetadataNamespace.test, "functionTemplate") != nil
                || meta.get(MetadataNamespace.test, "assertionAPI") != nil
                || meta.get(MetadataNamespace.test, "instantiationExamples") != nil
                || meta.get(MetadataNamespace.test, "setupFileContents") != nil
                || meta.get(MetadataNamespace.test, "moduleUnderTestImport") != nil
                || meta.get(MetadataNamespace.test, "testFileTemplate") != nil
                || meta.get(MetadataNamespace.test, "helperImports") != nil
                || meta.get(MetadataNamespace.test, "fixturePatterns") != nil
        }
    }

    // MARK: - Compaction

    /// Remove entries whose fields all match their resolved parent.
    /// This keeps storage minimal — only overrides are persisted.
    public mutating func compact() {
        let sorted = entries.keys.sorted { a, b in
            a.components(separatedBy: "/").count > b.components(separatedBy: "/").count
        }

        for dir in sorted where dir != "." && dir != "" {
            guard var meta = entries[dir] else { continue }
            let parentPath = parentDirectory(of: dir)
            let resolved = resolve(directory: parentPath)
            meta.removeMatching(resolved)
            if meta.isEmpty {
                entries.removeValue(forKey: dir)
            } else {
                entries[dir] = meta
            }
        }
    }

    private func parentDirectory(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty || parent == path ? "." : parent
    }

    // MARK: - Persistence

    /// Waits up to `seconds` for other programs that are using the files, so don't call it on the main thread.
    public func save(to projectRoot: String, tryingFor seconds: TimeInterval = 3) throws {
        try MetadataStorage.shared.save(self, to: projectRoot, tryingFor: seconds)
    }

    public static func load(from projectRoot: String) -> DirectoryMetadataStore? {
        MetadataStorage.shared.load(from: projectRoot)
    }

    public static func loadShard(for directory: String, from projectRoot: String) -> DirectoryMetadataStore? {
        MetadataStorage.shared.loadShard(for: directory, from: projectRoot)
    }

    public static func inferredProjectRoots(
        projectRoot: String,
        scanResult: ScanResult? = nil
    ) -> [String] {
        let standardizedRoot = (projectRoot as NSString).standardizingPath
        let store = load(from: standardizedRoot) ?? scanResult.map { build(from: $0) }
        let workspaceRoots = store?
            .resolve(directory: "")
            .get(MetadataNamespace.topology, "workspace_roots")?
            .stringList ?? ["."]

        var absoluteRoots: [String] = []
        for path in workspaceRoots {
            let absolute = (path == "." || path.isEmpty)
                ? standardizedRoot
                : ((standardizedRoot as NSString).appendingPathComponent(path) as NSString).standardizingPath
            if !absoluteRoots.contains(absolute) {
                absoluteRoots.append(absolute)
            }
        }
        if !absoluteRoots.contains(standardizedRoot) {
            absoluteRoots.insert(standardizedRoot, at: 0)
        }
        return absoluteRoots
    }
}

extension DirectoryMetadataStore {
    /// Return the raw lineage directories used during hierarchical resolution.
    /// The order matches resolution precedence: root entries first, then deeper
    /// directories toward the requested path.
    public func lineageDirectories(for directory: String) -> [String] {
        var lineage: [String] = []
        if entries[""] != nil {
            lineage.append("")
        }
        if entries["."] != nil {
            lineage.append(".")
        }

        let components = directory.components(separatedBy: "/")
            .filter { !$0.isEmpty && $0 != "." }
        var current = ""
        for component in components {
            current = current.isEmpty ? component : current + "/" + component
            if entries[current] != nil {
                lineage.append(current)
            }
        }

        return lineage
    }

    /// Return the deepest raw directory that contributes the requested namespace
    /// or namespace/key pair to a resolved lookup.
    public func originDirectory(
        for directory: String,
        namespace: String,
        key: String? = nil
    ) -> String? {
        guard !namespace.isEmpty else { return nil }

        var origin: String?
        for candidate in lineageDirectories(for: directory) {
            guard let metadata = entries[candidate] else { continue }
            guard let fields = metadata.namespace(namespace), !fields.isEmpty else { continue }
            if let key {
                if fields[key] != nil {
                    origin = candidate
                }
            } else {
                origin = candidate
            }
        }

        return origin
    }
}
