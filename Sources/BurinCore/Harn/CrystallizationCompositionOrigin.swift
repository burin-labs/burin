//
//  CrystallizationCompositionOrigin.swift
//  BurinCore
//
//  Reads composition-run lineage out of a `CrystallizationBundleRecord`
//  so the review UI can clearly distinguish bundles mined from Code Mode
//  composition runs from those mined from ordinary tool transcripts.
//
//  Harn marks composition-derived traces with `source == "composition_run"`
//  on the redacted fixtures and on each bundled `source_traces` entry.
//  The fixtures additionally carry the parent action (`kind == "composition_run"`,
//  `name == "execute_composition"`) and one child action per tool call,
//  tagged via `metadata.source_kind`. This file recovers that structure
//  without bouncing back through Harn so reviewers see snippet/binding
//  hashes, ceiling, and the child waterfall before promoting a candidate.
//

import Foundation

public struct CrystallizationCompositionChildOperation: Sendable, Equatable, Identifiable, Codable {
    public var id: String { toolCallId }
    public let toolCallId: String
    public let toolName: String
    public let operationIndex: Int
    public let requestedSideEffectLevel: String?
    public let status: String?

    public init(
        toolCallId: String,
        toolName: String,
        operationIndex: Int,
        requestedSideEffectLevel: String?,
        status: String?
    ) {
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.operationIndex = operationIndex
        self.requestedSideEffectLevel = requestedSideEffectLevel
        self.status = status
    }
}

public struct CrystallizationCompositionRun: Sendable, Equatable, Identifiable, Codable {
    public var id: String { runId }
    public let runId: String
    public let traceId: String
    public let sourceHash: String
    public let language: String
    public let snippetHash: String
    public let bindingManifestHash: String
    public let requestedSideEffectCeiling: String
    public let compositionSchemaVersion: Int
    public let ok: Bool
    public let failureCategory: String?
    public let childCount: Int
    public let childOperations: [CrystallizationCompositionChildOperation]

    public init(
        runId: String,
        traceId: String,
        sourceHash: String,
        language: String,
        snippetHash: String,
        bindingManifestHash: String,
        requestedSideEffectCeiling: String,
        compositionSchemaVersion: Int,
        ok: Bool,
        failureCategory: String?,
        childCount: Int,
        childOperations: [CrystallizationCompositionChildOperation]
    ) {
        self.runId = runId
        self.traceId = traceId
        self.sourceHash = sourceHash
        self.language = language
        self.snippetHash = snippetHash
        self.bindingManifestHash = bindingManifestHash
        self.requestedSideEffectCeiling = requestedSideEffectCeiling
        self.compositionSchemaVersion = compositionSchemaVersion
        self.ok = ok
        self.failureCategory = failureCategory
        self.childCount = childCount
        self.childOperations = childOperations
    }
}

/// Aggregated, candidate-level view of the composition lineage that fed
/// a crystallized workflow bundle.
public struct CrystallizationCompositionOrigin: Sendable, Equatable, Codable {
    public let runCount: Int
    public let snippetHashes: [String]
    public let bindingManifestHashes: [String]
    public let languages: [String]
    public let requestedSideEffectCeilings: [String]
    public let compositionSchemaVersions: [Int]
    /// All distinct child tool names observed across runs, in alphabetical order.
    public let childToolNames: [String]
    /// Whether every recovered run reported `ok: true`.
    public let allRunsOk: Bool
    public let runs: [CrystallizationCompositionRun]

    public init(
        runCount: Int,
        snippetHashes: [String],
        bindingManifestHashes: [String],
        languages: [String],
        requestedSideEffectCeilings: [String],
        compositionSchemaVersions: [Int],
        childToolNames: [String],
        allRunsOk: Bool,
        runs: [CrystallizationCompositionRun]
    ) {
        self.runCount = runCount
        self.snippetHashes = snippetHashes
        self.bindingManifestHashes = bindingManifestHashes
        self.languages = languages
        self.requestedSideEffectCeilings = requestedSideEffectCeilings
        self.compositionSchemaVersions = compositionSchemaVersions
        self.childToolNames = childToolNames
        self.allRunsOk = allRunsOk
        self.runs = runs
    }

    /// `true` once any of the manifest's `source_traces` carries the
    /// canonical composition marker. Cheaper than full derivation when the
    /// caller only needs to badge the row.
    public static func isCompositionDerived(manifest: CrystallizationBundleManifest) -> Bool {
        manifest.sourceTraces.contains { $0.sourceUrl == compositionRunMarker }
    }

    /// Derive the lineage from `record`. Returns `nil` when no source
    /// trace carries the composition marker. Returns a populated value
    /// even when the per-trace fixtures are missing from disk — the
    /// summary degrades gracefully so an inbox row still surfaces the
    /// composition badge for partial bundles.
    public static func derive(
        from record: CrystallizationBundleRecord,
        fileManager: FileManager = .default
    ) -> CrystallizationCompositionOrigin? {
        let compositionTraces = record.manifest.sourceTraces.filter {
            $0.sourceUrl == compositionRunMarker
        }
        guard !compositionTraces.isEmpty else { return nil }

        let traceFixturePaths = Dictionary(
            uniqueKeysWithValues: zip(
                record.manifest.fixtures.map(\.traceId),
                record.fixturePaths
            )
        )

        var runs: [CrystallizationCompositionRun] = []
        for sourceTrace in compositionTraces {
            guard let fixturePath = traceFixturePaths[sourceTrace.traceId],
                  let run = readRun(
                      fixturePath: fixturePath,
                      sourceTrace: sourceTrace,
                      fileManager: fileManager
                  )
            else { continue }
            runs.append(run)
        }

        var snippetHashes = Set<String>()
        var bindingManifestHashes = Set<String>()
        var languages = Set<String>()
        var ceilings = Set<String>()
        var schemaVersions = Set<Int>()
        var childToolNames = Set<String>()
        var allOk = true
        for run in runs {
            snippetHashes.insert(run.snippetHash)
            bindingManifestHashes.insert(run.bindingManifestHash)
            languages.insert(run.language)
            ceilings.insert(run.requestedSideEffectCeiling)
            schemaVersions.insert(run.compositionSchemaVersion)
            run.childOperations.forEach { childToolNames.insert($0.toolName) }
            if !run.ok { allOk = false }
        }

        return CrystallizationCompositionOrigin(
            runCount: compositionTraces.count,
            snippetHashes: snippetHashes.sorted(),
            bindingManifestHashes: bindingManifestHashes.sorted(),
            languages: languages.sorted(),
            requestedSideEffectCeilings: ceilings.sorted(),
            compositionSchemaVersions: schemaVersions.sorted(),
            childToolNames: childToolNames.sorted(),
            allRunsOk: allOk,
            runs: runs.sorted { $0.runId < $1.runId }
        )
    }

    private static let compositionRunMarker = "composition_run"
    private static let parentSourceKind = "composition_parent_run"
    private static let childSourceKind = "composition_child_call"

    private static func readRun(
        fixturePath: String,
        sourceTrace: CrystallizationBundleSourceTrace,
        fileManager: FileManager
    ) -> CrystallizationCompositionRun? {
        guard fileManager.fileExists(atPath: fixturePath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: fixturePath)),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any]
        else { return nil }
        guard let actions = object["actions"] as? [[String: Any]],
              !actions.isEmpty
        else { return nil }
        guard let parent = actions.first(where: { isParent(action: $0) }) else { return nil }

        let parentMetadata = parent["metadata"] as? [String: Any] ?? [:]
        let parentInputs = parent["inputs"] as? [String: Any] ?? [:]
        let runId = (parentMetadata["composition_run_id"] as? String)
            ?? (object["flow"] as? [String: Any])?["trace_id"] as? String
            ?? sourceTrace.traceId
        let language = parentInputs["language"] as? String ?? ""
        let snippetHash = parentInputs["snippet_hash"] as? String
            ?? sourceTrace.sourceHash
        let bindingManifestHash = parentInputs["binding_manifest_hash"] as? String ?? ""
        let ceiling = parentInputs["requested_side_effect_ceiling"] as? String ?? ""
        let schemaVersion = parentMetadata["composition_schema_version"] as? Int ?? 0
        let ok = parentMetadata["ok"] as? Bool ?? true
        let failureCategory = parentMetadata["failure_category"] as? String
        let childCount = parentMetadata["child_count"] as? Int ?? 0

        let childActions = actions.filter { isChild(action: $0) }
        let children = childActions.enumerated().map { offset, action -> CrystallizationCompositionChildOperation in
            let metadata = action["metadata"] as? [String: Any] ?? [:]
            let actionId = action["id"] as? String ?? "composition_child_\(offset)"
            let toolCallId = metadata["composition_tool_call_id"] as? String ?? actionId
            let name = action["name"] as? String ?? "<unknown>"
            let level = metadata["requested_side_effect_level"] as? String
            let status = metadata["status"] as? String
            let operationIndex = (actionId.split(separator: "_").compactMap { Int($0) }.last) ?? offset
            return CrystallizationCompositionChildOperation(
                toolCallId: toolCallId,
                toolName: name,
                operationIndex: operationIndex,
                requestedSideEffectLevel: level,
                status: status
            )
        }

        return CrystallizationCompositionRun(
            runId: runId,
            traceId: sourceTrace.traceId,
            sourceHash: sourceTrace.sourceHash,
            language: language,
            snippetHash: snippetHash,
            bindingManifestHash: bindingManifestHash,
            requestedSideEffectCeiling: ceiling,
            compositionSchemaVersion: schemaVersion,
            ok: ok,
            failureCategory: failureCategory,
            childCount: childCount,
            childOperations: children
        )
    }

    private static func isParent(action: [String: Any]) -> Bool {
        if (action["metadata"] as? [String: Any])?["source_kind"] as? String == parentSourceKind {
            return true
        }
        return (action["kind"] as? String) == "composition_run"
    }

    private static func isChild(action: [String: Any]) -> Bool {
        (action["metadata"] as? [String: Any])?["source_kind"] as? String == childSourceKind
    }
}

public extension CrystallizationBundleRecord {
    /// Convenience accessor that lazily derives the composition origin
    /// from the bundle on disk. Returns `nil` for bundles mined from
    /// ordinary tool transcripts.
    func compositionOrigin(fileManager: FileManager = .default) -> CrystallizationCompositionOrigin? {
        CrystallizationCompositionOrigin.derive(from: self, fileManager: fileManager)
    }
}
