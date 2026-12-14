//
//  ContextDigestManifest.swift
//  BurinCore
//
//  Tracks generated context digest artifacts and the metadata revision
//  they were derived from.
//

import Foundation

public struct ContextDigestManifest: Codable, Equatable, Sendable {
    public static let fileName = "manifest.json"
    public static let currentVersion = 2

    public struct ProvenanceHash: Codable, Equatable, Sendable {
        public let directory: String
        public let structureHash: String?
        public let contentHash: String?

        public init(
            directory: String,
            structureHash: String?,
            contentHash: String?
        ) {
            self.directory = Self.manifestDirectory(directory)
            self.structureHash = structureHash
            self.contentHash = contentHash
        }

        private static func manifestDirectory(_ directory: String) -> String {
            let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "." : trimmed
        }
    }

    public struct Artifact: Codable, Equatable, Sendable {
        public let id: String
        public let file: String
        public let pathScope: String
        public let language: String
        public let outputRole: String
        public let contractVersion: Int
        public let provenanceHashes: [ProvenanceHash]
        public let generatedAt: Date
        public let confidence: Double
        public let freshness: String
        public let tokenCount: Int
        public let sourceMetadataDirectories: [String]
        public let source: String
        public let generationModel: String

        public init(
            id: String,
            file: String,
            pathScope: String,
            language: String,
            outputRole: String,
            contractVersion: Int,
            provenanceHashes: [ProvenanceHash],
            generatedAt: Date,
            confidence: Double,
            freshness: String,
            tokenCount: Int,
            sourceMetadataDirectories: [String],
            source: String = "context_digest_generator",
            generationModel: String = "deterministic-context-digest-generator"
        ) {
            self.id = id
            self.file = file
            self.pathScope = Self.manifestDirectory(pathScope)
            self.language = language
            self.outputRole = Self.normalizedOutputRole(outputRole)
            self.contractVersion = contractVersion
            self.provenanceHashes = provenanceHashes.sorted { left, right in
                left.directory < right.directory
            }
            self.generatedAt = generatedAt
            self.confidence = confidence
            self.freshness = freshness
            self.tokenCount = tokenCount
            self.sourceMetadataDirectories = sourceMetadataDirectories
                .map(Self.manifestDirectory)
                .sorted()
            self.source = source
            self.generationModel = generationModel
        }

        private static func manifestDirectory(_ directory: String) -> String {
            let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "." : trimmed
        }

        private static func normalizedOutputRole(_ outputRole: String) -> String {
            let normalized = outputRole.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "test" || normalized == "tests" {
                return "test"
            }
            if normalized == "mixed" {
                return "mixed"
            }
            return "source"
        }
    }

    public let version: Int
    public let generatedAt: Date
    public let metadataGeneratedAt: Date?
    public let enrichmentContractVersion: Int
    public let files: [String]
    public let artifacts: [Artifact]

    public init(
        version: Int = ContextDigestManifest.currentVersion,
        generatedAt: Date = Date(),
        metadataGeneratedAt: Date?,
        enrichmentContractVersion: Int,
        files: [String],
        artifacts: [Artifact] = []
    ) {
        self.version = version
        self.generatedAt = generatedAt
        self.metadataGeneratedAt = metadataGeneratedAt
        self.enrichmentContractVersion = enrichmentContractVersion
        self.files = files.sorted()
        self.artifacts = artifacts.sorted { left, right in
            if left.file == right.file {
                return left.id < right.id
            }
            return left.file < right.file
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        metadataGeneratedAt = try container.decodeIfPresent(Date.self, forKey: .metadataGeneratedAt)
        enrichmentContractVersion = try container.decode(Int.self, forKey: .enrichmentContractVersion)
        files = try container.decodeIfPresent([String].self, forKey: .files)?.sorted() ?? []
        artifacts = (try container.decodeIfPresent([Artifact].self, forKey: .artifacts) ?? [])
            .sorted { left, right in
                if left.file == right.file {
                    return left.id < right.id
                }
                return left.file < right.file
            }
    }

    public static func path(projectRoot: String) -> String {
        (projectRoot as NSString)
            .appendingPathComponent(".burin/context-digests/\(fileName)")
    }

    public static func load(projectRoot: String) -> ContextDigestManifest? {
        let path = Self.path(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ContextDigestManifest.self, from: data)
    }

    public func save(projectRoot: String) throws {
        let path = Self.path(projectRoot: projectRoot)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
    }

    public func isCurrent(
        for metadataStore: DirectoryMetadataStore,
        digestNames: [String]
    ) -> Bool {
        Set(currentArtifactFiles(for: metadataStore, digestNames: digestNames)) == Set(digestNames)
    }

    public func currentArtifactFiles(
        for metadataStore: DirectoryMetadataStore,
        digestNames: [String]
    ) -> [String] {
        guard version == Self.currentVersion else {
            return []
        }
        guard enrichmentContractVersion >= metadataStore.enrichmentContractVersion else {
            return []
        }
        guard let metadataGeneratedAt else {
            return []
        }
        guard metadataGeneratedAt >= metadataStore.generatedAt.addingTimeInterval(-1) else {
            return []
        }
        guard Set(files) == Set(digestNames) else {
            return []
        }
        guard !artifacts.isEmpty || digestNames.isEmpty else {
            return []
        }

        let digestSet = Set(digestNames)
        let artifactFiles = artifacts.map(\.file)
        guard artifactFiles.count == digestNames.count,
              Set(artifactFiles) == digestSet,
              Set(artifactFiles).count == artifactFiles.count else {
            return []
        }
        return artifacts
            .filter { digestSet.contains($0.file) }
            .filter { artifactIsCurrent($0, metadataStore: metadataStore) }
            .map(\.file)
            .sorted()
    }

    private func artifactIsCurrent(
        _ artifact: Artifact,
        metadataStore: DirectoryMetadataStore
    ) -> Bool {
        guard artifact.contractVersion >= metadataStore.enrichmentContractVersion else {
            return false
        }
        guard artifact.freshness == "fresh" || artifact.freshness == "ready" else {
            return false
        }

        for manifestDirectory in artifact.sourceMetadataDirectories {
            guard Self.metadataEntry(for: manifestDirectory, in: metadataStore) != nil else {
                return false
            }
        }

        for provenance in artifact.provenanceHashes {
            guard let current = Self.metadataEntry(for: provenance.directory, in: metadataStore) else {
                return false
            }
            if provenance.structureHash != current.structureHash {
                return false
            }
            if provenance.contentHash != current.contentHash {
                return false
            }
        }
        return true
    }

    fileprivate static func metadataEntry(
        for manifestDirectory: String,
        in metadataStore: DirectoryMetadataStore
    ) -> DirectoryMetadata? {
        let directory = storeDirectory(manifestDirectory)
        if directory.isEmpty {
            return metadataStore.entries[""] ?? metadataStore.entries["."]
        }
        return metadataStore.entries[directory]
    }

    private static func storeDirectory(_ manifestDirectory: String) -> String {
        let trimmed = manifestDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "." ? "" : trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case generatedAt
        case metadataGeneratedAt
        case enrichmentContractVersion
        case files
        case artifacts
    }
}

public struct ContextDigestClaimDriftRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let artifactID: String
    public let artifactFile: String
    public let artifactTitle: String
    public let directory: String
    public let relativePath: String
    public let state: String
    public let reason: String
    public let storedStructureHash: String?
    public let currentStructureHash: String?
    public let storedContentHash: String?
    public let currentContentHash: String?
    public let tokenCount: Int
    public let generatedAt: Date

    public init(
        id: String,
        artifactID: String,
        artifactFile: String,
        artifactTitle: String,
        directory: String,
        relativePath: String,
        state: String,
        reason: String,
        storedStructureHash: String?,
        currentStructureHash: String?,
        storedContentHash: String?,
        currentContentHash: String?,
        tokenCount: Int,
        generatedAt: Date
    ) {
        self.id = id
        self.artifactID = artifactID
        self.artifactFile = artifactFile
        self.artifactTitle = artifactTitle
        self.directory = directory
        self.relativePath = relativePath
        self.state = state
        self.reason = reason
        self.storedStructureHash = storedStructureHash
        self.currentStructureHash = currentStructureHash
        self.storedContentHash = storedContentHash
        self.currentContentHash = currentContentHash
        self.tokenCount = tokenCount
        self.generatedAt = generatedAt
    }
}

public struct ContextDigestDriftInventory: Codable, Equatable, Sendable {
    public let records: [ContextDigestClaimDriftRecord]
    public let currentClaimCount: Int
    public let totalClaimCount: Int

    public var staleCount: Int {
        records.filter { $0.state == "stale" }.count
    }

    public var unverifiedCount: Int {
        records.filter { $0.state == "unverified" }.count
    }

    public var driftCount: Int {
        records.count
    }

    public var affectedArtifactCount: Int {
        Set(records.map(\.artifactFile)).count
    }

    public var affectedTokenCount: Int {
        var seen: Set<String> = []
        return records.reduce(0) { total, record in
            guard seen.insert(record.artifactFile).inserted else {
                return total
            }
            return total + record.tokenCount
        }
    }

    private struct DriftRecordIssue {
        let state: String
        let reason: String
        let current: DirectoryMetadata?
    }

    public static let empty = ContextDigestDriftInventory(
        records: [],
        currentClaimCount: 0,
        totalClaimCount: 0
    )

    public init(
        records: [ContextDigestClaimDriftRecord],
        currentClaimCount: Int,
        totalClaimCount: Int
    ) {
        self.records = records.sorted { left, right in
            if left.artifactFile == right.artifactFile {
                if left.directory == right.directory {
                    return left.id < right.id
                }
                return left.directory < right.directory
            }
            return left.artifactFile < right.artifactFile
        }
        self.currentClaimCount = currentClaimCount
        self.totalClaimCount = totalClaimCount
    }

    public static func capture(
        projectRoot: String,
        metadataStore: DirectoryMetadataStore
    ) -> ContextDigestDriftInventory {
        guard let manifest = ContextDigestManifest.load(projectRoot: projectRoot) else {
            return .empty
        }
        return capture(manifest: manifest, metadataStore: metadataStore)
    }

    public static func capture(
        manifest: ContextDigestManifest,
        metadataStore: DirectoryMetadataStore
    ) -> ContextDigestDriftInventory {
        var records: [ContextDigestClaimDriftRecord] = []
        var currentClaimCount = 0
        var totalClaimCount = 0

        for artifact in manifest.artifacts {
            let provenanceHashes = artifact.provenanceHashes
            let provenanceEntries: [ContextDigestManifest.ProvenanceHash]
            if provenanceHashes.isEmpty {
                provenanceEntries = fallbackProvenanceEntries(for: artifact)
            } else {
                provenanceEntries = provenanceHashes
            }

            for (index, provenance) in provenanceEntries.enumerated() {
                totalClaimCount += 1
                guard let record = driftRecord(
                    artifact: artifact,
                    provenance: provenance,
                    index: index,
                    metadataStore: metadataStore
                ) else {
                    currentClaimCount += 1
                    continue
                }
                records.append(record)
            }
        }

        return ContextDigestDriftInventory(
            records: records,
            currentClaimCount: currentClaimCount,
            totalClaimCount: totalClaimCount
        )
    }

    private static func fallbackProvenanceEntries(
        for artifact: ContextDigestManifest.Artifact
    ) -> [ContextDigestManifest.ProvenanceHash] {
        let directories = artifact.sourceMetadataDirectories.isEmpty
            ? [artifact.pathScope]
            : artifact.sourceMetadataDirectories
        return directories.map {
            ContextDigestManifest.ProvenanceHash(
                directory: $0,
                structureHash: nil,
                contentHash: nil
            )
        }
    }

    private static func driftRecord(
        artifact: ContextDigestManifest.Artifact,
        provenance: ContextDigestManifest.ProvenanceHash,
        index: Int,
        metadataStore: DirectoryMetadataStore
    ) -> ContextDigestClaimDriftRecord? {
        guard let current = ContextDigestManifest.metadataEntry(
            for: provenance.directory,
            in: metadataStore
        ) else {
            return record(
                artifact: artifact,
                provenance: provenance,
                index: index,
                issue: DriftRecordIssue(
                    state: "unverified",
                    reason: "Directory metadata is missing for \(provenance.directory).",
                    current: nil
                )
            )
        }

        var mismatches: [String] = []
        var hasUnverifiedAnchor = false
        if provenance.structureHash == nil {
            mismatches.append("structure hash was not recorded")
            hasUnverifiedAnchor = true
        } else if provenance.structureHash != current.structureHash {
            mismatches.append("structure hash changed")
        }

        if provenance.contentHash == nil {
            mismatches.append("content hash was not recorded")
            hasUnverifiedAnchor = true
        } else if provenance.contentHash != current.contentHash {
            mismatches.append("content hash changed")
        }

        guard !mismatches.isEmpty else {
            return nil
        }

        let state = hasUnverifiedAnchor ? "unverified" : "stale"
        return record(
            artifact: artifact,
            provenance: provenance,
            index: index,
            issue: DriftRecordIssue(
                state: state,
                reason: mismatches.joined(separator: ", "),
                current: current
            )
        )
    }

    private static func record(
        artifact: ContextDigestManifest.Artifact,
        provenance: ContextDigestManifest.ProvenanceHash,
        index: Int,
        issue: DriftRecordIssue
    ) -> ContextDigestClaimDriftRecord {
        let title = "\(artifact.outputRole.capitalized) directory context for \(artifact.pathScope)"
        return ContextDigestClaimDriftRecord(
            id: "\(artifact.id):\(index):\(provenance.directory)",
            artifactID: artifact.id,
            artifactFile: artifact.file,
            artifactTitle: title,
            directory: provenance.directory,
            relativePath: ".burin/context-digests/\(artifact.file)",
            state: issue.state,
            reason: issue.reason,
            storedStructureHash: provenance.structureHash,
            currentStructureHash: issue.current?.structureHash,
            storedContentHash: provenance.contentHash,
            currentContentHash: issue.current?.contentHash,
            tokenCount: artifact.tokenCount,
            generatedAt: artifact.generatedAt
        )
    }
}
