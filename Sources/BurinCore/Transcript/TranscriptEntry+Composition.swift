// TranscriptEntry+Composition.swift
// Composition-run and supervision event value types.

import Foundation

// MARK: - Composition run entry

/// Lifecycle for a governed Harn composition run.
public enum CompositionRunStatus: String, Sendable, Equatable, Codable {
    case running
    case completed
    case failed

    public var isTerminal: Bool {
        self == .completed || self == .failed
    }
}

/// One child binding operation emitted by Harn's composition event contract.
///
/// A child operation deliberately keeps its own side-effect level and tool
/// annotation kind. Renderers must not infer the whole parent run is read-only
/// from `CompositionRunEntry.requestedSideEffectCeiling`; Harn policy decisions
/// live on each child.
public struct CompositionChildOperationEntry: Identifiable, Sendable, Equatable {
    public var runID: String
    public var toolCallID: String
    public var toolName: String
    public var operationIndex: Int
    public var annotationKind: ACPToolKind?
    public var requestedSideEffectLevel: String
    public var policyContext: ACPValue?
    public var rawInput: ACPValue?
    public var status: String?
    public var rawOutput: ACPValue?
    public var error: String?
    public var errorCategory: String?
    public var executor: ACPToolExecutor?
    public var durationMs: UInt64?
    public var executionDurationMs: UInt64?

    public var id: String {
        if !toolCallID.isEmpty { return toolCallID }
        return "\(runID):\(operationIndex)"
    }

    public init(
        runID: String,
        toolCallID: String,
        toolName: String,
        operationIndex: Int,
        annotationKind: ACPToolKind? = nil,
        requestedSideEffectLevel: String = "",
        policyContext: ACPValue? = nil,
        rawInput: ACPValue? = nil,
        status: String? = nil,
        rawOutput: ACPValue? = nil,
        error: String? = nil,
        errorCategory: String? = nil,
        executor: ACPToolExecutor? = nil,
        durationMs: UInt64? = nil,
        executionDurationMs: UInt64? = nil
    ) {
        self.runID = runID
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.operationIndex = operationIndex
        self.annotationKind = annotationKind
        self.requestedSideEffectLevel = requestedSideEffectLevel
        self.policyContext = policyContext
        self.rawInput = rawInput
        self.status = status
        self.rawOutput = rawOutput
        self.error = error
        self.errorCategory = errorCategory
        self.executor = executor
        self.durationMs = durationMs
        self.executionDurationMs = executionDurationMs
    }
}

/// Parent row for a Harn governed composition run. This is a grouping overlay
/// for Harn's `composition_*` agent events, not a replacement for child
/// tool-call audit. Session exports and UI renderers can show one collapsed
/// snippet row while preserving child operation details.
public struct CompositionRunEntry: Identifiable, Sendable, Equatable {
    public var runID: String
    public var language: String
    public var snippetHash: String
    public var bindingManifestHash: String
    public var requestedSideEffectCeiling: String
    public var status: CompositionRunStatus
    public var stdout: String?
    public var stderr: String?
    public var artifacts: [ACPValue]
    public var result: ACPValue?
    public var failureCategory: String?
    public var error: String?
    public var durationMs: UInt64?
    public var metadata: ACPValue?
    public var children: [CompositionChildOperationEntry]
    public var createdAt: Date
    public var updatedAt: Date

    public var id: String { runID }

    // swiftlint:disable:next function_default_parameter_at_end
    public init(
        runID: String,
        language: String = "",
        snippetHash: String = "",
        bindingManifestHash: String = "",
        requestedSideEffectCeiling: String = "",
        status: CompositionRunStatus = .running,
        stdout: String? = nil,
        stderr: String? = nil,
        artifacts: [ACPValue] = [],
        result: ACPValue? = nil,
        failureCategory: String? = nil,
        error: String? = nil,
        durationMs: UInt64? = nil,
        metadata: ACPValue? = nil,
        children: [CompositionChildOperationEntry] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.runID = runID
        self.language = language
        self.snippetHash = snippetHash
        self.bindingManifestHash = bindingManifestHash
        self.requestedSideEffectCeiling = requestedSideEffectCeiling
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.artifacts = artifacts
        self.result = result
        self.failureCategory = failureCategory
        self.error = error
        self.durationMs = durationMs
        self.metadata = metadata
        self.children = children
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Supervision events

/// Policy-hook decision (issue burin-labs/harn#824) or canonical ACP
/// `session/request_permission` outcome surfaced as a first-class
/// transcript row so users can see *why* a tool call was approved,
/// denied, rewritten, or escalated. Pre- and post-execution policy hooks
/// land here too once Harn surfaces them via session/update.
///
/// Renderers should treat unknown `kind` values as `.requested` to keep
/// future Harn additions visible rather than silently dropped.
public struct SupervisionEventEntry: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable, Codable {
        /// Permission requested by the agent; awaiting human response.
        case requested
        /// User (or auto-approval policy) granted the call.
        case granted
        /// User (or deterministic deny pattern) rejected the call.
        case denied
        /// Pre-hook rewrote the request (e.g. swapped shell mode,
        /// trimmed env, narrowed cwd). Reason carries the diff summary.
        case rewritten
        /// Pre-hook deferred to a human reviewer. Reason carries the
        /// risk label set ("destructive", "outside_workspace", …).
        case escalated
        /// Post-hook flagged the result as unsafe / suspicious.
        case flagged
    }

    public let id: UUID
    public var kind: Kind
    /// Tool name the policy ran against. May be empty for global hooks.
    public var toolName: String
    /// Optional ACP toolCallId so renderers can co-locate the supervision
    /// row beside its triggering tool call.
    public var toolCallId: String?
    /// Free-form rationale: the user-typed reject reason, the deny
    /// pattern that matched, the hook's risk label, the rewrite diff
    /// summary, etc.
    public var reason: String
    /// Optional risk labels (`"destructive"`, `"outside_workspace"`,
    /// `"network_exfil"`) that the hook attached to the decision. Used
    /// for visual chips in the renderer.
    public var labels: [String]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        toolName: String,
        toolCallId: String? = nil,
        reason: String,
        labels: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.toolName = toolName
        self.toolCallId = toolCallId
        self.reason = reason
        self.labels = labels
        self.createdAt = createdAt
    }

    /// Forgiving wire-decode constructor: an unrecognized `rawKind` lands
    /// on `.requested` rather than failing the envelope decode. Mirrors
    /// the same forgiving stance as `ToolCallError.init(rawCategory:…)`.
    public init(
        rawKind: String?,
        toolName: String,
        toolCallId: String? = nil,
        reason: String,
        labels: [String] = []
    ) {
        self.id = UUID()
        self.kind = rawKind.flatMap(Kind.init(rawValue:)) ?? .requested
        self.toolName = toolName
        self.toolCallId = toolCallId
        self.reason = reason
        self.labels = labels
        self.createdAt = Date()
    }
}
