//
//  ProjectContextReadiness.swift
//  BurinCore
//
//  Shared context-readiness snapshot for the IDE, host/TUI command surface,
//  and turn traces.
//

import Foundation

/// Canonical durable-context artifact kinds for the IDE inspector, TUI, host
/// JSON, and pipeline traces.
public enum ContextArtifactKind: String, CaseIterable, Codable, Sendable {
    case deterministicScan = "deterministic_scan"
    case llmEnrichment = "llm_enrichment"
    case contextDigest = "context_digest"
    case template
    case memory
    case promptLibrarian = "prompt_librarian"
    case humanHypothesis = "human_hypothesis"
    case patternLearning = "pattern_learning"

    /// Human-readable component title used in cards and CLI output.
    public var componentTitle: String {
        switch self {
        case .deterministicScan: return "Deterministic scan"
        case .llmEnrichment: return "LLM enrichment"
        case .contextDigest: return "Directory context"
        case .template: return "Templates"
        case .memory: return "Memories"
        case .promptLibrarian: return "Prompt librarian"
        case .humanHypothesis: return "Human hypotheses"
        case .patternLearning: return "Pattern learning"
        }
    }

    /// Component id used for stable cross-surface lookup. Plural where
    /// the readiness card groups multiple artifacts.
    public var componentId: String {
        switch self {
        case .deterministicScan: return "deterministic_scan"
        case .llmEnrichment: return "llm_enrichment"
        case .contextDigest: return "context_digests"
        case .template: return "templates"
        case .memory: return "memories"
        case .promptLibrarian: return "prompt_librarian"
        case .humanHypothesis: return "human_hypotheses"
        case .patternLearning: return "pattern_learning"
        }
    }
}

public struct ProjectContextReadinessArtifact: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let source: String
    public let provenance: String
    public let freshness: String
    public let relativePath: String?
    public let detail: String

    public init(
        id: String,
        kind: String,
        title: String,
        source: String,
        freshness: String,
        relativePath: String? = nil,
        detail: String = "",
        provenance: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.source = source
        self.provenance = provenance ?? relativePath ?? source
        self.freshness = freshness
        self.relativePath = relativePath
        self.detail = detail
    }

    public init(
        id: String,
        kind: ContextArtifactKind,
        title: String,
        source: String,
        freshness: String,
        relativePath: String? = nil,
        detail: String = "",
        provenance: String? = nil
    ) {
        self.init(
            id: id,
            kind: kind.rawValue,
            title: title,
            source: source,
            freshness: freshness,
            relativePath: relativePath,
            detail: detail,
            provenance: provenance
        )
    }

    /// Wire-format ACP object used by every host surface that returns
    /// loaded-artifact provenance. Centralized so IDE/TUI/headless callers
    /// can never drift in field names or shape.
    public var acpObject: ACPValue {
        .object([
            "id": .string(id),
            "kind": .string(kind),
            "title": .string(title),
            "source": .string(source),
            "provenance": .string(provenance),
            "freshness": .string(freshness),
            "relative_path": .string(relativePath ?? ""),
            "detail": .string(detail)
        ])
    }
}

public struct ProjectContextReadinessComponent: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let summary: String
    public let count: Int
    public let stale: Bool
    public let gaps: [String]
    public let artifacts: [ProjectContextReadinessArtifact]

    public init(
        id: String,
        title: String,
        state: String,
        summary: String,
        count: Int,
        stale: Bool = false,
        gaps: [String] = [],
        artifacts: [ProjectContextReadinessArtifact] = []
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.summary = summary
        self.count = count
        self.stale = stale
        self.gaps = gaps
        self.artifacts = artifacts
    }
}

public struct ProjectContextReadinessMaintenance: Codable, Equatable, Sendable {
    public let pendingCount: Int
    public let runningLane: String?
    public let failedCount: Int
    public let permanentlyFailedCount: Int
    public let lastRunAt: Date?
    public let documentationDriftCount: Int
    public let documentationDriftStaleCount: Int
    public let documentationDriftUnverifiedCount: Int

    public init(
        pendingCount: Int,
        runningLane: String?,
        failedCount: Int,
        permanentlyFailedCount: Int,
        lastRunAt: Date?,
        documentationDriftCount: Int = 0,
        documentationDriftStaleCount: Int = 0,
        documentationDriftUnverifiedCount: Int = 0
    ) {
        self.pendingCount = pendingCount
        self.runningLane = runningLane
        self.failedCount = failedCount
        self.permanentlyFailedCount = permanentlyFailedCount
        self.lastRunAt = lastRunAt
        self.documentationDriftCount = documentationDriftCount
        self.documentationDriftStaleCount = documentationDriftStaleCount
        self.documentationDriftUnverifiedCount = documentationDriftUnverifiedCount
    }

    public static let empty = ProjectContextReadinessMaintenance(
        pendingCount: 0,
        runningLane: nil,
        failedCount: 0,
        permanentlyFailedCount: 0,
        lastRunAt: nil
    )

    public static func capture(projectRoot: String) -> ProjectContextReadinessMaintenance {
        guard let state = MaintenanceQueueStore.load(projectRoot: projectRoot) else {
            return .empty
        }
        let permanent = state.failed.filter { $0.attempts >= MaintenanceQueueStore.maxAttempts }.count
        return ProjectContextReadinessMaintenance(
            pendingCount: state.pending.count,
            runningLane: state.runningLane,
            failedCount: state.failed.count,
            permanentlyFailedCount: permanent,
            lastRunAt: state.lastRunAt
        )
    }

    public func withDocumentationDrift(
        _ inventory: ContextDigestDriftInventory
    ) -> ProjectContextReadinessMaintenance {
        ProjectContextReadinessMaintenance(
            pendingCount: pendingCount,
            runningLane: runningLane,
            failedCount: failedCount,
            permanentlyFailedCount: permanentlyFailedCount,
            lastRunAt: lastRunAt,
            documentationDriftCount: inventory.driftCount,
            documentationDriftStaleCount: inventory.staleCount,
            documentationDriftUnverifiedCount: inventory.unverifiedCount
        )
    }

    /// Single-line summary suitable for `/context` output and the TUI status
    /// bar. Empty string when there's nothing to surface.
    public var statusLine: String {
        if pendingCount == 0 && failedCount == 0 && runningLane == nil && documentationDriftCount == 0 {
            return ""
        }
        var parts: [String] = []
        parts.append("Pending: \(pendingCount)")
        if let runningLane {
            parts.append("Running: \(runningLane)")
        } else {
            parts.append("Running: 0")
        }
        if failedCount > 0 {
            let retryable = max(0, failedCount - permanentlyFailedCount)
            if permanentlyFailedCount > 0 {
                parts.append(
                    "Failed: \(failedCount) (\(retryable) retryable, \(permanentlyFailedCount) permanent — /context retry)"
                )
            } else {
                parts.append("Failed: \(failedCount) (retry with /context retry)")
            }
        }
        if documentationDriftCount > 0 {
            parts.append(
                "Directory context drift: \(documentationDriftCount) (\(documentationDriftStaleCount) stale, \(documentationDriftUnverifiedCount) unverified)"
            )
        }
        return parts.metadataJoined()
    }
}

public struct ProjectContextReadiness: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let projectRoot: String
    public let intake: ProjectIntakeStatus
    public let executionReadiness: String
    public let ready: Bool
    public let components: [ProjectContextReadinessComponent]
    public let gaps: [String]
    public let staleComponents: [String]
    public let maintenance: ProjectContextReadinessMaintenance
    public let contextDigestDrift: ContextDigestDriftInventory

    public var artifacts: [ProjectContextReadinessArtifact] {
        components.flatMap(\.artifacts)
    }

    public var traceArtifacts: [ProjectContextReadinessArtifact] {
        artifacts.filter { artifact in
            artifact.freshness != "missing"
        }
    }

    public var hasGaps: Bool {
        !gaps.isEmpty
    }

    public var hasStaleComponents: Bool {
        !staleComponents.isEmpty
    }

    public var oneLineSummary: String {
        let state = ready ? "ready" : executionReadiness
        let gapSuffix = gaps.isEmpty ? "" : ", \(gaps.count) gap\(gaps.count == 1 ? "" : "s")"
        let staleSuffix = staleComponents.isEmpty
            ? ""
            : ", \(staleComponents.count) stale component\(staleComponents.count == 1 ? "" : "s")"
        let driftSuffix = contextDigestDrift.driftCount == 0
            ? ""
            : ", drift=\(contextDigestDrift.driftCount)"
        let scan = intake.hasScanResult ? "yes" : "no"
        return [
            "Context \(state): scan=\(scan)",
            "metadata=\(intake.metadataReadyState)",
            "digests=\(intake.skillCount)",
            "templates=\(intake.templateCount)\(gapSuffix)\(staleSuffix)\(driftSuffix)"
        ].joined(separator: ", ")
    }

    public init(
        capturedAt: Date,
        projectRoot: String,
        intake: ProjectIntakeStatus,
        executionReadiness: String,
        ready: Bool,
        components: [ProjectContextReadinessComponent],
        gaps: [String],
        staleComponents: [String],
        maintenance: ProjectContextReadinessMaintenance = .empty,
        contextDigestDrift: ContextDigestDriftInventory = .empty
    ) {
        self.capturedAt = capturedAt
        self.projectRoot = projectRoot
        self.intake = intake
        self.executionReadiness = executionReadiness
        self.ready = ready
        self.components = components
        self.gaps = gaps
        self.staleComponents = staleComponents
        self.maintenance = maintenance
        self.contextDigestDrift = contextDigestDrift
    }

    public static func capture(
        projectRoot: String,
        scanResult: ScanResult? = nil,
        metadataStore: DirectoryMetadataStore? = nil,
        memories: ProjectMemoryListing? = nil,
        now: Date = Date()
    ) -> ProjectContextReadiness {
        let inputs = prepareCaptureInputs(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: metadataStore
        )
        let promptFragments = loadAcceptedPromptFragments(projectRoot: inputs.normalizedRoot)
        let hypothesisRecords = (try? HumanHypothesisStore().listHypotheses(workspaceRoot: inputs.normalizedRoot)) ?? []
        return assemble(
            inputs: inputs,
            now: now,
            memories: memories,
            promptFragments: promptFragments,
            hypothesisRecords: hypothesisRecords
        )
    }

    /// Async overload that routes read-only prompts/hypotheses loads through a
    /// `LibrarianRegistry`. Missing lanes fall back independently to the
    /// concrete stores so a partially registered test or embedded host does not
    /// report false-empty readiness.
    ///
    /// Memories come from `knowledge/memory` (`ProjectMemoryClient`). Callers
    /// that show readiness pass the list they loaded; a turn-start capture
    /// passes nil and the memory component reads "not checked" instead of a
    /// false zero.
    public static func capture(
        projectRoot: String,
        scanResult: ScanResult? = nil,
        metadataStore: DirectoryMetadataStore? = nil,
        librarianRegistry: LibrarianRegistry?,
        memories: ProjectMemoryListing? = nil,
        now: Date = Date()
    ) async -> ProjectContextReadiness {
        let inputs = prepareCaptureInputs(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: metadataStore
        )
        let promptFragments: [PromptLibrarianFragment]
        let hypothesisRecords: [HumanHypothesisRecord]
        if let registry = librarianRegistry {
            let lanes = Set(await registry.lanes())
            if lanes.contains(.prompts) {
                promptFragments = await registry.query(
                    LibrarianQuery(
                        lane: .prompts,
                        projectRoot: inputs.normalizedRoot,
                        filter: LibrarianFilter(status: "accepted")
                    )
                ).compactMap { if case let .prompt(value) = $0 { return value } else { return nil } }
            } else {
                promptFragments = loadAcceptedPromptFragments(projectRoot: inputs.normalizedRoot)
            }
            if lanes.contains(.hypotheses) {
                hypothesisRecords = await registry.query(
                    LibrarianQuery(lane: .hypotheses, projectRoot: inputs.normalizedRoot)
                ).compactMap { if case let .hypothesis(value) = $0 { return value } else { return nil } }
            } else {
                hypothesisRecords = (try? HumanHypothesisStore().listHypotheses(
                    workspaceRoot: inputs.normalizedRoot
                )) ?? []
            }
        } else {
            promptFragments = loadAcceptedPromptFragments(projectRoot: inputs.normalizedRoot)
            hypothesisRecords = (try? HumanHypothesisStore().listHypotheses(workspaceRoot: inputs.normalizedRoot)) ?? []
        }
        return assemble(
            inputs: inputs,
            now: now,
            memories: memories,
            promptFragments: promptFragments,
            hypothesisRecords: hypothesisRecords
        )
    }

    /// Pre-computed normalized inputs shared by the sync + async capture
    /// entry points so they produce identical component payloads.
    private struct CaptureInputs {
        let normalizedRoot: String
        let scanResult: ScanResult?
        let metadataStore: DirectoryMetadataStore
        let intake: ProjectIntakeStatus
    }

    private static func prepareCaptureInputs(
        projectRoot: String,
        scanResult: ScanResult?,
        metadataStore: DirectoryMetadataStore?
    ) -> CaptureInputs {
        let normalizedRoot = (projectRoot as NSString).standardizingPath
        let effectiveScanResult = scanResult ?? ScanResultCache.loadLastKnown(projectRoot: normalizedRoot)
        let store = metadataStore ?? DirectoryMetadataStore.load(from: normalizedRoot) ?? DirectoryMetadataStore()
        let intake = ProjectIntakeStatus.capture(
            projectRoot: normalizedRoot,
            scanResult: effectiveScanResult,
            metadataStore: store
        )
        return CaptureInputs(
            normalizedRoot: normalizedRoot,
            scanResult: effectiveScanResult,
            metadataStore: store,
            intake: intake
        )
    }

    private static func loadAcceptedPromptFragments(projectRoot: String) -> [PromptLibrarianFragment] {
        guard let store = try? PromptLibrarianStore(projectRoot: projectRoot) else { return [] }
        return store.loadLibrary().filter { $0.status == "accepted" }
    }

    private static func assemble(
        inputs: CaptureInputs,
        now: Date,
        memories: ProjectMemoryListing?,
        promptFragments: [PromptLibrarianFragment],
        hypothesisRecords: [HumanHypothesisRecord]
    ) -> ProjectContextReadiness {
        let contextDigestDrift = ContextDigestDriftInventory.capture(
            projectRoot: inputs.normalizedRoot,
            metadataStore: inputs.metadataStore
        )
        var components: [ProjectContextReadinessComponent] = []
        components.append(
            scanComponent(
                projectRoot: inputs.normalizedRoot,
                scanResult: inputs.scanResult,
                intake: inputs.intake
            )
        )
        components.append(
            metadataComponent(
                projectRoot: inputs.normalizedRoot,
                store: inputs.metadataStore,
                scanResult: inputs.scanResult,
                intake: inputs.intake
            )
        )
        components.append(
            contextDigestComponent(
                projectRoot: inputs.normalizedRoot,
                metadataStore: inputs.metadataStore,
                intake: inputs.intake,
                drift: contextDigestDrift
            )
        )
        components.append(templateComponent(projectRoot: inputs.normalizedRoot, intake: inputs.intake))
        components.append(memoryComponent(memories: memories))
        components.append(
            promptLibrarianComponent(projectRoot: inputs.normalizedRoot, acceptedFragments: promptFragments)
        )
        components.append(hypothesisComponent(records: hypothesisRecords, now: now))
        components.append(patternLearningComponent(projectRoot: inputs.normalizedRoot))

        let gaps = components.flatMap(\.gaps)
        let staleComponents = components.filter(\.stale).map(\.title)
        let maintenance = ProjectContextReadinessMaintenance.capture(projectRoot: inputs.normalizedRoot)
            .withDocumentationDrift(contextDigestDrift)
        return ProjectContextReadiness(
            capturedAt: now,
            projectRoot: inputs.normalizedRoot,
            intake: inputs.intake,
            executionReadiness: inputs.intake.executionReadiness,
            ready: inputs.intake.readyForExecution && staleComponents.isEmpty,
            components: components,
            gaps: gaps,
            staleComponents: staleComponents,
            maintenance: maintenance,
            contextDigestDrift: contextDigestDrift
        )
    }

    /// ACP payload returned by every host surface that exposes intake
    /// state (workspace daemon `project.intake_status` RPC, Harn host
    /// capability `handleProjectIntakeStatus`). Centralising the encoding
    /// here guarantees IDE, TUI, and headless callers read the same
    /// fields and ordering — the parity contract issue #800 asks for.
    public func intakeStatusACP(traceArtifactLimit: Int = 20) -> ACPValue {
        .object([
            "has_scan_result": .bool(intake.hasScanResult),
            "scan_coverage": .string(intake.scanCoverage?.rawValue ?? "unknown"),
            "file_count": .int(intake.fileCount),
            "symbol_count": .int(intake.symbolCount),
            "metadata_entry_count": .int(intake.metadataEntryCount),
            "metadata_missing_count": .int(intake.metadataMissingCount),
            "metadata_ready_state": .string(intake.metadataReadyState),
            "metadata_stale_count": .int(intake.metadataStaleCount),
            "metadata_gap_count": .int(intake.metadataGapCount),
            "has_tier2_metadata": .bool(intake.hasTier2Metadata),
            "enrichment_failure_count": .int(intake.enrichmentFailureCount),
            "context_digest_count": .int(intake.contextDigestCount),
            "context_digest_missing_count": .int(intake.contextDigestMissingCount),
            "fresh_context_digest_count": .int(intake.freshContextDigestCount),
            "stale_context_digest_count": .int(intake.staleContextDigestCount),
            "context_digest_drift_count": .int(contextDigestDrift.driftCount),
            "context_digest_drift_stale_count": .int(contextDigestDrift.staleCount),
            "context_digest_drift_unverified_count": .int(contextDigestDrift.unverifiedCount),
            "skill_count": .int(intake.skillCount),
            "skills_exist": .bool(intake.skillsExist),
            "skills_ready": .bool(intake.skillsReady),
            "template_count": .int(intake.templateCount),
            "template_version": .int(intake.templateVersion),
            "templates_ready": .bool(intake.templatesReady),
            "needs_enrichment": .bool(intake.needsEnrichment),
            "execution_readiness": .string(executionReadiness),
            "context_readiness_summary": .string(oneLineSummary),
            "context_gaps": .array(gaps.map { .string($0) }),
            "context_stale_components": .array(staleComponents.map { .string($0) }),
            "context_artifacts": .array(
                traceArtifacts.prefix(max(0, traceArtifactLimit)).map(\.acpObject)
            ),
            "context_digest_drift_records": .array(
                contextDigestDrift.records.prefix(max(0, traceArtifactLimit)).map { record in
                    .object([
                        "id": .string(record.id),
                        "artifact_id": .string(record.artifactID),
                        "artifact_file": .string(record.artifactFile),
                        "directory": .string(record.directory),
                        "state": .string(record.state),
                        "reason": .string(record.reason),
                        "relative_path": .string(record.relativePath),
                        "token_count": .int(record.tokenCount)
                    ])
                }
            ),
            "ready": .bool(ready),
            "maintenance_pending_count": .int(maintenance.pendingCount),
            "maintenance_failed_count": .int(maintenance.failedCount),
            "maintenance_permanently_failed_count": .int(maintenance.permanentlyFailedCount),
            "maintenance_running_lane": .string(maintenance.runningLane ?? ""),
            "maintenance_documentation_drift_count": .int(maintenance.documentationDriftCount)
        ])
    }

    public func renderCompactText(maxArtifacts: Int = 12) -> String {
        var lines: [String] = [
            "Context readiness: \(ready ? "ready" : executionReadiness)",
            "Project: \(projectRoot)",
            "Summary: \(oneLineSummary)"
        ]

        let maintenanceLine = maintenance.statusLine
        if !maintenanceLine.isEmpty {
            lines.append("Maintenance: \(maintenanceLine)")
        }

        lines.append("")

        for component in components {
            let stale = component.stale ? " stale" : ""
            lines.append("- \(component.title): \(component.state)\(stale) - \(component.summary)")
        }

        if !gaps.isEmpty {
            lines.append("")
            lines.append("Gaps:")
            lines.append(contentsOf: gaps.map { "- \($0)" })
        }

        let shownArtifacts = traceArtifacts.prefix(max(0, maxArtifacts))
        if !shownArtifacts.isEmpty {
            lines.append("")
            lines.append("Loaded context artifacts:")
            for artifact in shownArtifacts {
                let path = artifact.relativePath.map { " \($0)" } ?? ""
                lines.append(
                    "- \(artifact.id) [\(artifact.freshness)] \(artifact.source)\(path)"
                )
            }
        }

        lines.append("")
        lines.append("Affordances: /context analyze, /context retry")
        return lines.joined(separator: "\n")
    }
}

private extension ProjectContextReadiness {
    static func scanComponent(
        projectRoot: String,
        scanResult: ScanResult?,
        intake: ProjectIntakeStatus
    ) -> ProjectContextReadinessComponent {
        let kind = ContextArtifactKind.deterministicScan
        let path = ".burin/index/scan-result.json"
        guard let scanResult else {
            return ProjectContextReadinessComponent(
                id: kind.componentId,
                title: kind.componentTitle,
                state: "missing",
                summary: "No cached scan result",
                count: 0,
                gaps: ["Run Analyze now to create the deterministic scan cache."],
                artifacts: [
                    ProjectContextReadinessArtifact(
                        id: "scan-result",
                        kind: kind,
                        title: "Scan result",
                        source: "hostlib_scanner",
                        freshness: "missing",
                        relativePath: path,
                        detail: "No scan-result.json was found."
                    )
                ]
            )
        }

        let freshness = fileExists(projectRoot: projectRoot, relativePath: path) ? "cached" : "live"
        let languageSummary = scanResult.project.languages.map(\.name).joined(separator: ", ")
        let coverage = scanResult.scanCoverage
        let state: String
        let gap: String?
        switch coverage {
        case .complete:
            state = "ready"
            gap = nil
        case .fileLimit:
            state = "partial"
            gap = "Scan reached its file limit; unscanned files remain unverified."
        case .stale:
            state = "partial"
            gap = "Scanner refresh failed; cached files remain useful, but new or changed files are unverified."
        case .unavailable:
            state = "missing"
            gap = "Project scanner unavailable; retry Analyze to collect project evidence."
        case nil:
            state = "partial"
            gap = "Scan coverage is unknown in this older cache; rescan before treating missing files as absent."
        }
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: state,
            summary: scanSummary(intake: intake, languageSummary: languageSummary),
            count: intake.fileCount,
            stale: state != "ready",
            gaps: gap.map { [$0] } ?? [],
            artifacts: [
                ProjectContextReadinessArtifact(
                    id: "scan-result",
                    kind: kind,
                    title: "Scan result",
                    source: "hostlib_scanner",
                    freshness: state == "ready" ? freshness : state,
                    relativePath: path,
                    detail: "\(intake.fileCount) files, \(intake.symbolCount) symbols; coverage=\(coverage?.rawValue ?? "unknown")"
                )
            ]
        )
    }

    static func metadataComponent(
        projectRoot: String,
        store: DirectoryMetadataStore,
        scanResult _: ScanResult?,
        intake: ProjectIntakeStatus
    ) -> ProjectContextReadinessComponent {
        let metadataSource = metadataSourcePath(projectRoot: projectRoot)
        let stale = intake.metadataStaleCount > 0
        var gaps: [String] = []
        if intake.needsEnrichment {
            gaps.append("LLM enrichment has not produced convention metadata yet.")
        }
        if intake.enrichmentFailureCount > 0 {
            let dirs = store.enrichmentFailureDirectories.prefix(5).joined(separator: ", ")
            let plural = intake.enrichmentFailureCount == 1 ? "" : "s"
            let suffix = dirs.isEmpty ? "." : ": \(dirs)."
            gaps.append("Retry \(intake.enrichmentFailureCount) enrichment gap\(plural)\(suffix)")
        }
        if stale {
            gaps.append("Metadata is older than the latest deterministic scan.")
        }

        let freshness: String
        if store.entries.isEmpty {
            freshness = "missing"
        } else if stale {
            freshness = "stale"
        } else if intake.hasEnrichmentGaps {
            freshness = "gaps"
        } else if intake.needsEnrichment {
            freshness = "partial"
        } else {
            freshness = "ready"
        }

        let kind = ContextArtifactKind.llmEnrichment
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: intake.metadataReadyState,
            summary: metadataSummary(intake: intake),
            count: intake.metadataEntryCount,
            stale: stale,
            gaps: gaps,
            artifacts: [
                ProjectContextReadinessArtifact(
                    id: "directory-metadata",
                    kind: kind,
                    title: "Directory metadata",
                    source: "harn_metadata",
                    freshness: freshness,
                    relativePath: metadataSource,
                    detail: "\(intake.metadataEntryCount) directories"
                )
            ]
        )
    }

    static func templateComponent(
        projectRoot: String,
        intake: ProjectIntakeStatus
    ) -> ProjectContextReadinessComponent {
        let library = TemplateLibrary.load(from: projectRoot)
        let templates = library.manifest.templates.sorted { $0.id < $1.id }
        var gaps: [String] = []
        if library.manifest.version < TemplateManifest.currentVersion {
            gaps.append("Template manifest version is older than the current schema.")
        }
        if templates.isEmpty {
            gaps.append("No reusable file or snippet templates were discovered.")
        }
        if templates.contains(where: { $0.scope == .file && ($0.sampleFile ?? "").isEmpty }) {
            gaps.append("One or more file templates lacks sample-file provenance.")
        }
        let state = ProjectIntakeStatus.templatesAreReady(library) ? "ready" : "missing"
        let kind = ContextArtifactKind.template
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: state,
            summary: templateSummary(intake: intake),
            count: intake.templateCount,
            gaps: gaps,
            artifacts: templates.prefix(10).map { template in
                ProjectContextReadinessArtifact(
                    id: "template:\(template.id)",
                    kind: kind,
                    title: template.label,
                    source: "template_discovery",
                    freshness: state == "ready" ? "ready" : "partial",
                    relativePath: ".burin/templates/files/\(template.fileName)",
                    detail: [
                        template.language,
                        template.category,
                        template.sampleFile.map { "sample=\($0)" }
                    ].compactMap { $0 }.joined(separator: ", ")
                )
            }
        )
    }

    /// Build the prompt-librarian component. Accepted library fragments are
    /// pre-loaded by the caller; the store is re-opened only for pending
    /// proposals because those are review-queue state, not prompt records.
    static func promptLibrarianComponent(
        projectRoot: String,
        acceptedFragments: [PromptLibrarianFragment]
    ) -> ProjectContextReadinessComponent {
        let kind = ContextArtifactKind.promptLibrarian
        guard let store = try? PromptLibrarianStore(projectRoot: projectRoot) else {
            return ProjectContextReadinessComponent(
                id: kind.componentId,
                title: kind.componentTitle,
                state: "unavailable",
                summary: "Store unavailable",
                count: 0,
                gaps: ["Prompt-librarian store could not be opened."]
            )
        }
        let accepted = acceptedFragments
        let pending = store.loadPending().proposals
        let gaps = pending.isEmpty ? [] : [reviewPromptLibrarianGap(count: pending.count)]
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: accepted.isEmpty ? "empty" : "ready",
            summary: "\(accepted.count) accepted, \(pending.count) pending",
            count: accepted.count,
            gaps: gaps,
            artifacts: accepted.prefix(8).map { fragment in
                ProjectContextReadinessArtifact(
                    id: "librarian:\(fragment.id)",
                    kind: kind,
                    title: fragment.title,
                    source: fragment.provenance,
                    freshness: "ready",
                    relativePath: ".burin/agent-context/burin.agent_context.prompt_librarian.library.jsonl",
                    detail: "\(fragment.tokenBudget) token budget"
                )
            }
        )
    }

    /// Build the human-hypothesis component from already-loaded
    /// records. Same dual-path rationale as `memoryComponent`.
    static func hypothesisComponent(
        records: [HumanHypothesisRecord],
        now: Date
    ) -> ProjectContextReadinessComponent {
        let kind = ContextArtifactKind.humanHypothesis
        let active = records.filter { [.active, .verifying, .stale].contains($0.status) }
        let stale = active.contains { $0.status == .stale || ($0.expiresAt.map { $0 <= now } ?? false) }
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: active.isEmpty ? "empty" : stale ? "stale" : "ready",
            summary: "\(active.count) active/verifying",
            count: active.count,
            stale: stale,
            gaps: stale ? ["Re-check stale human hypotheses before relying on them."] : [],
            artifacts: active.prefix(6).map { hypothesis in
                ProjectContextReadinessArtifact(
                    id: "hypothesis:\(hypothesis.id)",
                    kind: kind,
                    title: hypothesis.title,
                    source: hypothesis.source?.label ?? hypothesis.author,
                    freshness: hypothesis.status.rawValue,
                    relativePath: ".burin/agent-context/burin.agent_context.hypotheses.jsonl",
                    detail: "scope=\(hypothesis.scopeKind.rawValue):\(hypothesis.scopeValue)"
                )
            }
        )
    }

    static func patternLearningComponent(projectRoot: String) -> ProjectContextReadinessComponent {
        let kind = ContextArtifactKind.patternLearning
        guard let reader = try? PatternLearningSnapshotReader(projectRoot: projectRoot) else {
            return ProjectContextReadinessComponent(
                id: kind.componentId,
                title: kind.componentTitle,
                state: "empty",
                summary: "No pattern memory",
                count: 0
            )
        }
        let stats = reader.stats()
        let pending = reader.loadPending().proposals
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: stats.enabled ? "ready" : "disabled",
            summary: "\(stats.observationCount) observations, \(stats.pendingCount) pending",
            count: stats.observationCount,
            gaps: pending.isEmpty ? [] : [reviewPatternLearningGap(count: pending.count)],
            artifacts: pending.prefix(6).map { proposal in
                ProjectContextReadinessArtifact(
                    id: "learning:\(proposal.id)",
                    kind: kind,
                    title: proposal.title,
                    source: proposal.source,
                    freshness: "pending",
                    relativePath: PatternLearningSnapshotReader.memoryEventsRelativePath,
                    detail: "support=\(proposal.support)"
                )
            }
        )
    }

    static func scanSummary(intake: ProjectIntakeStatus, languageSummary: String) -> String {
        let suffix = languageSummary.isEmpty ? "" : " | \(languageSummary)"
        return "\(intake.fileCount) files, \(intake.symbolCount) symbols\(suffix)"
    }

    static func metadataSummary(intake: ProjectIntakeStatus) -> String {
        let tier2 = intake.hasTier2Metadata ? "yes" : "no"
        return "\(intake.metadataEntryCount) directories, tier2=\(tier2), stale=\(intake.metadataStaleCount), gaps=\(intake.metadataGapCount)"
    }

    static func templateSummary(intake: ProjectIntakeStatus) -> String {
        let plural = intake.templateCount == 1 ? "" : "s"
        return "\(intake.templateCount) template\(plural), manifest v\(intake.templateVersion)"
    }

    static func reviewPromptLibrarianGap(count: Int) -> String {
        let plural = count == 1 ? "" : "s"
        return "Review \(count) prompt-librarian fragment\(plural)."
    }

    static func reviewPatternLearningGap(count: Int) -> String {
        let plural = count == 1 ? "" : "s"
        return "Review \(count) learned skill proposal\(plural)."
    }

    static func metadataSourcePath(projectRoot: String) -> String {
        if let paths = HarnVMBridge.runtimePaths(projectRoot: projectRoot) {
            return relativePath(paths.metadataRoot, projectRoot: projectRoot)
        }
        return ".harn/metadata"
    }

    static func fileExists(projectRoot: String, relativePath: String) -> Bool {
        FileManager.default.fileExists(
            atPath: (projectRoot as NSString).appendingPathComponent(relativePath)
        )
    }

    static func modificationDate(path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    static func relativePath(_ path: String, projectRoot: String) -> String {
        let normalizedRoot = (projectRoot as NSString).standardizingPath
        let normalizedPath = (path as NSString).standardizingPath
        if normalizedPath == normalizedRoot { return "." }
        if normalizedPath.hasPrefix(normalizedRoot + "/") {
            return String(normalizedPath.dropFirst(normalizedRoot.count + 1))
        }
        return normalizedPath
    }
}
