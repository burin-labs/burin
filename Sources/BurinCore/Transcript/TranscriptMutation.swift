// TranscriptMutation.swift
// Partial tool-call updates and the transcript store mutation enum.

import Foundation

// MARK: - Patch / mutation values

/// Partial update applied to an existing `ToolCallEntry` via
/// `TranscriptMutation.updateToolCall`. Every field is optional; only
/// non-nil fields overwrite the existing value. To explicitly clear a
/// streaming buffer (e.g. drop `rawInputPartial` once `rawInput` is
/// finalized) use the `clearRawInputPartial` flag — distinguishing
/// "leave this field alone" from "blank it out" is a recurring footgun in
/// patch APIs.
public struct ToolCallPatch: Sendable, Equatable {
    public var name: String?
    public var title: String?
    public var kind: ACPToolKind?
    public var executor: ACPToolExecutor?
    public var lifecycle: ToolCallLifecycle?
    public var rawInput: ACPValue?
    public var rawInputPartial: String?
    public var clearRawInputPartial: Bool
    public var rawOutput: ACPValue?
    public var error: ToolCallError?
    public var clearError: Bool
    public var totalDurationMs: UInt64?
    public var executionDurationMs: UInt64?
    /// Replace the entire `command` summary. Always overrides any
    /// previous value when non-nil. To clear it, set `clearCommand`.
    public var command: CommandLifecycleSummary?
    public var clearCommand: Bool
    /// Audit metadata from `std/llm/tool_middleware`. Merged with any
    /// existing audit on the entry — `summary` and `kind` overwrite,
    /// `layers` are appended (deduped) so multi-arrival audit events
    /// (e.g. `with_required_reason` then `with_summary`) compose
    /// rather than clobber.
    public var audit: ToolCallAudit?
    public var endedAt: Date?

    public init(
        name: String? = nil,
        title: String? = nil,
        kind: ACPToolKind? = nil,
        executor: ACPToolExecutor? = nil,
        lifecycle: ToolCallLifecycle? = nil,
        rawInput: ACPValue? = nil,
        rawInputPartial: String? = nil,
        clearRawInputPartial: Bool = false,
        rawOutput: ACPValue? = nil,
        error: ToolCallError? = nil,
        clearError: Bool = false,
        totalDurationMs: UInt64? = nil,
        executionDurationMs: UInt64? = nil,
        command: CommandLifecycleSummary? = nil,
        clearCommand: Bool = false,
        audit: ToolCallAudit? = nil,
        endedAt: Date? = nil
    ) {
        self.name = name
        self.title = title
        self.kind = kind
        self.executor = executor
        self.lifecycle = lifecycle
        self.rawInput = rawInput
        self.rawInputPartial = rawInputPartial
        self.clearRawInputPartial = clearRawInputPartial
        self.rawOutput = rawOutput
        self.error = error
        self.clearError = clearError
        self.totalDurationMs = totalDurationMs
        self.executionDurationMs = executionDurationMs
        self.command = command
        self.clearCommand = clearCommand
        self.audit = audit
        self.endedAt = endedAt
    }
}

/// The single mutation surface for `TranscriptStore`. Renderers,
/// adapters, and tests construct these and feed them to
/// `TranscriptStore.apply(_:)`.
///
/// Out-of-order semantics: `updateToolCall` and `finishToolCall` are
/// upserts. If no entry with the given `toolCallId` exists yet, the store
/// auto-creates one with the patch's name / kind (or a placeholder name)
/// and then applies the patch. This matches harn's emission contract,
/// where a `tool_call_update` may legitimately precede the initial
/// `tool_call` envelope on flaky transports.
public enum TranscriptMutation: Sendable {
    case appendUserMessage(id: UUID, text: String, createdAt: Date)

    case beginAssistantText(id: UUID, initial: String, createdAt: Date)
    case appendAssistantText(id: UUID, delta: String)
    case finishAssistantText(id: UUID)

    case beginThinking(id: UUID, initial: String, createdAt: Date)
    case appendThinking(id: UUID, delta: String)
    case finishThinking(id: UUID)

    /// Upsert a reminder lane row. A non-empty `dedupeKey` replaces the
    /// previous row for that key; otherwise `reminderID` is the identity.
    case upsertReminder(ReminderEntry)
    /// Upsert an agent-emitted artifact row, keyed by `artifactId`.
    case upsertArtifact(ArtifactEntry)

    /// Upsert a suspended child-agent lane row. A worker handle is the
    /// stable identity; later resumed/cancelled lifecycle events patch the
    /// same row instead of appending a second status row.
    case upsertSubagentSuspension(SubagentSuspensionEntry)

    /// Remove a child-agent lane row after the user explicitly forgets a
    /// stale checkpoint handle.
    case removeSubagentSuspension(handle: String)

    case beginToolCall(toolCallId: String, name: String, kind: ACPToolKind?, lifecycle: ToolCallLifecycle, startedAt: Date)
    case updateToolCall(toolCallId: String, patch: ToolCallPatch)
    case finishToolCall(toolCallId: String, lifecycle: ToolCallLifecycle, endedAt: Date)

    /// Finish only the same unfinished call, even if its wire ID was reused.
    case finishToolCallIfCurrent(toolCallId: String, instanceID: UUID, lifecycle: ToolCallLifecycle, endedAt: Date)

    /// Remove a tool call row for a call Harn never ran: one batched past
    /// the running effect phase, or skipped after a blocking result.
    case discardToolCall(toolCallId: String)

    /// Upsert a grouped Harn composition run emitted over the
    /// `_harn/agentEvent` extension. Multiple events with the same run id
    /// merge into one transcript row while child operations are preserved.
    case upsertCompositionRun(CompositionRunEntry)

    /// Append a first-class supervision event (issue #445). Used by
    /// `HarnHostServer+Permissions` and the future Harn command-policy
    /// hook adapter to surface deny / approval / rewrite outcomes in
    /// the transcript timeline rather than leaving them as opaque
    /// command failures.
    case appendSupervisionEvent(SupervisionEventEntry)

    /// Append a typed persona handoff emitted by Harn. Handoff content is
    /// modeled separately from raw transcript text so renderers can show
    /// source, target, evidence, questions, side-effect budget, and
    /// receipts without exposing hidden reasoning or opaque metadata.
    case appendHandoffEvent(HandoffEventEntry)

    /// Append a `channel.emit` audit row (B-08). Dedupes on `event_id` —
    /// duplicate envelopes (e.g. SSE reconnect replay) update in place
    /// rather than fanning out a second row.
    case appendChannelEmit(ChannelEmitEntry)

    /// Append a `channel.match` audit row (B-08). Dedupes on the
    /// `(eventId, triggerId, bindingKey)` triple.
    case appendChannelMatch(ChannelMatchEntry)

    /// Append a settlement-agent drain decision (B-07). Dedupes on the
    /// `(pipelineId, itemId, decidedAtTurn)` triple so audit-stream
    /// replay never doubles up cards.
    case appendDrainDecision(DrainDecisionEntry)

    /// Append a Harn transcript projection marker. Projection markers
    /// explain when the model-visible prefix differs from the immutable
    /// raw audit transcript.
    case appendTranscriptProjection(TranscriptProjectionEntry)

    /// Append a Harn transcript compaction audit marker.
    case appendTranscriptCompaction(TranscriptCompactionEntry)

    case clear
}

/// Delta emitted on `TranscriptStore.subscribe()` for non-SwiftUI
/// consumers (CLI, TUI bridge). One event per applied mutation, in
/// commit order.
