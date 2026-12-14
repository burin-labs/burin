//
//  TranscriptStore.swift
//  BurinCore
//
//  Observable in-memory store for the canonical transcript model. Every Burin transcript surface
//  (CLI, TUI bridge, IDE) reads from this single source of truth instead
//  of maintaining its own mirror.
//
//  Design notes:
//
//  - Single mutation entry point: `apply(_ mutation: TranscriptMutation)`.
//    This is intentionally narrower than the AgentDelegate surface so B2
//    (`TranscriptACPRouter`) is the only piece that has to know how to
//    translate ACP envelopes into transcript shape. CLI and IDE never
//    construct mutations directly today.
//
//  - Two consumer surfaces:
//      1. SwiftUI / Combine: when the platform has Combine, the store
//         conforms to `ObservableObject` with a coalesced
//         `objectWillChange.send()` on the main queue. This
//         lets SwiftUI views observe `entries` directly with
//         `@ObservedObject` / `@StateObject`.
//      2. AsyncStream: cross-platform `subscribe()` returns an
//         `AsyncStream<TranscriptStoreEvent>` of deltas — what CLI and
//         the TUI bridge consume on Linux where Combine doesn't exist.
//
//  - Thread-safe by construction: all mutating state lives behind a
//    `MutexBox<State>` (the same primitive `HarnSessionRegistry` and
//    `LSPClient` use). Reads return value-type snapshots; writes go
//    through `apply(_:)`, which atomically commits the mutation and then
//    fans out the resulting event under the lock-released path.
//
//  - Forward compatibility: optional fields on `ToolCallEntry` (executor,
//    durations, kind) stay nil until Phase A enrichments (H1–H5) start
//    populating them. Renderers must tolerate missing values.
//
//  Cross-platform: Foundation only on Linux. Combine is opt-in behind
//  `#if canImport(Combine)`; nothing in the apply / dispatch path
//  depends on it.
//

import Foundation

#if canImport(Combine)
import Combine
#endif

/// Observable in-memory transcript store. Owns the canonical
/// `[TranscriptEntry]` list every Burin surface renders.
///
/// Instantiate one per agent session (CLI run, IDE conversation, TUI
/// session). The store has no implicit `shared` singleton — every consumer
/// holds an explicit reference so multiple concurrent sessions (e.g. the
/// IDE's branched chat tabs) stay isolated.
public final class TranscriptStore: @unchecked Sendable {

    // MARK: - Internal state

    private struct State {
        var entries: [TranscriptEntry] = []
        var indexById: [String: Int] = [:]
        var continuations: [UUID: AsyncStream<TranscriptStoreEvent>.Continuation] = [:]
        #if canImport(Combine)
        var combineNotificationScheduled = false
        #endif
    }

    private let mutex = MutexBox<State>(initialState: State())

    // MARK: - Combine surface (Apple only)

    #if canImport(Combine)
    /// `ObservableObject` change publisher. SwiftUI consumers attach
    /// implicitly via `@ObservedObject` / `@StateObject`. Mutations may arrive
    /// on transport queues, but publication is coalesced onto the main queue so
    /// AttributeGraph is never entered from a Harn reader thread.
    public let objectWillChange = ObservableObjectPublisher()
    #endif

    // MARK: - Init

    public init() {}

    // MARK: - Read API

    /// Snapshot of the current transcript. Each call returns a fresh
    /// value-type copy — safe to hand to a different thread / actor.
    public var entries: [TranscriptEntry] {
        mutex.withLock { $0.entries }
    }

    /// Number of entries currently in the store. Cheaper than reading
    /// `entries` when callers only need a count.
    public var count: Int {
        mutex.withLock { $0.entries.count }
    }

    /// Look up a single entry by its compound `TranscriptEntry.id`. Returns
    /// nil if no entry matches — useful for renderers that key off ids
    /// they were handed previously.
    public func entry(for id: String) -> TranscriptEntry? {
        mutex.withLock { state in
            guard let index = state.indexById[id] else { return nil }
            return state.entries[index]
        }
    }

    /// Look up a tool call by its ACP `toolCallId`. Renderers usually
    /// already have the compound id from `TranscriptEntry.id`; this
    /// helper exists for the common case where only the raw ACP id is
    /// known (e.g. correlating an out-of-band log line back to its row).
    public func toolCall(for toolCallId: String) -> ToolCallEntry? {
        guard case .toolCall(let entry) = entry(for: "tool:\(toolCallId)") else { return nil }
        return entry
    }

    /// Look up a governed composition run by Harn `runId`.
    public func compositionRun(for runID: String) -> CompositionRunEntry? {
        guard case .compositionRun(let entry) = entry(for: "composition:\(runID)") else { return nil }
        return entry
    }

    /// Look up a suspended child agent by its Harn worker handle.
    public func subagentSuspension(for handle: String) -> SubagentSuspensionEntry? {
        guard case .subagentSuspension(let entry) = entry(for: "subagent-suspension:\(handle)") else {
            return nil
        }
        return entry
    }

    // MARK: - Write API

    /// Apply a single mutation atomically. Always safe to call from any
    /// thread / actor. Out-of-order tool-call updates are upserted
    /// (auto-creating a placeholder entry if needed) — see
    /// `TranscriptMutation` docs for full semantics.
    public func apply(_ mutation: TranscriptMutation) {
        let events: [TranscriptStoreEvent] = mutex.withLock { state in
            applyLocked(&state, mutation)
        }
        for event in events {
            broadcast(event)
        }
        #if canImport(Combine)
        if !events.isEmpty {
            scheduleObjectWillChange()
        }
        #endif
    }

    // MARK: - Subscribe API

    /// Subscribe to the delta event stream. The returned `AsyncStream`
    /// emits one `TranscriptStoreEvent` per applied mutation, in commit
    /// order. Cancelling the stream (or letting it deinit) automatically
    /// removes the continuation from the store. Multiple subscribers are
    /// supported; each receives every event.
    ///
    /// Note: this stream replays *new* events only — it doesn't ship the
    /// current `entries` as a backfill. Subscribers that need the
    /// existing state should call `entries` once at subscribe time.
    public func subscribe() -> AsyncStream<TranscriptStoreEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            mutex.withLock { state in
                state.continuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.mutex.withLock { state in
                    state.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    // MARK: - Locked-region apply

    private func applyLocked(_ state: inout State, _ mutation: TranscriptMutation) -> [TranscriptStoreEvent] {
        if let events = applyStreamingTextMutationLocked(&state, mutation) {
            return events
        }
        if let events = applyAuditMutationLocked(&state, mutation) {
            return events
        }

        switch mutation {
        case .beginAssistantText, .appendAssistantText, .finishAssistantText,
             .beginThinking, .appendThinking, .finishThinking:
            return []

        case .appendUserMessage(let id, let text, let createdAt):
            let entry = TranscriptEntry.userMessage(
                UserMessageEntry(id: id, text: text, createdAt: createdAt)
            )
            return [appendLocked(&state, entry)]

        case .upsertReminder(let entry):
            return upsertReminderLocked(&state, entry: entry)

        case .upsertArtifact(let entry):
            return upsertArtifactLocked(&state, entry: entry)

        case .upsertSubagentSuspension(let entry):
            return upsertSubagentSuspensionLocked(&state, entry: entry)

        case .removeSubagentSuspension(let handle):
            return removeEntryLocked(&state, id: "subagent-suspension:\(handle)")

        case .beginToolCall(let toolCallId, let name, let kind, let lifecycle, let startedAt):
            return beginToolCallLocked(
                &state,
                toolCallId: toolCallId,
                name: name,
                kind: kind,
                lifecycle: lifecycle,
                startedAt: startedAt
            )

        case .updateToolCall(let toolCallId, let patch):
            return updateToolCallLocked(&state, toolCallId: toolCallId, patch: patch)

        case .finishToolCall(let toolCallId, let lifecycle, let endedAt):
            var patch = ToolCallPatch(lifecycle: lifecycle, endedAt: endedAt)
            // Streaming partial buffer is meaningless after the call
            // terminates; clear it so renderers don't display stale
            // half-args after the row has settled.
            patch.clearRawInputPartial = true
            return updateToolCallLocked(&state, toolCallId: toolCallId, patch: patch)

        case .discardToolCall(let toolCallId):
            return removeEntryLocked(&state, id: "tool:\(toolCallId)")

        case .upsertCompositionRun(let entry):
            return upsertCompositionRunLocked(&state, entry: entry)

        case .clear:
            state.entries.removeAll()
            state.indexById.removeAll()
            return [.cleared]

        default:
            return []
        }
    }

    // MARK: - Helpers

    private func applyStreamingTextMutationLocked(
        _ state: inout State,
        _ mutation: TranscriptMutation
    ) -> [TranscriptStoreEvent]? {
        switch mutation {
        case .beginAssistantText(let id, let initial, let createdAt):
            let entry = TranscriptEntry.assistantText(
                AssistantTextEntry(id: id, text: initial, isStreaming: true, createdAt: createdAt)
            )
            return [appendLocked(&state, entry)]

        case .appendAssistantText(let id, let delta):
            return mutateAssistantTextLocked(&state, id: id) { existing in
                existing.text += delta
            }

        case .finishAssistantText(let id):
            return mutateAssistantTextLocked(&state, id: id) { existing in
                existing.isStreaming = false
            }

        case .beginThinking(let id, let initial, let createdAt):
            let entry = TranscriptEntry.thinking(
                ThinkingEntry(id: id, text: initial, isStreaming: true, createdAt: createdAt)
            )
            return [appendLocked(&state, entry)]

        case .appendThinking(let id, let delta):
            return mutateThinkingLocked(&state, id: id) { existing in
                existing.text += delta
            }

        case .finishThinking(let id):
            return mutateThinkingLocked(&state, id: id) { existing in
                existing.isStreaming = false
            }

        default:
            return nil
        }
    }

    private func appendLocked(_ state: inout State, _ entry: TranscriptEntry) -> TranscriptStoreEvent {
        let index = state.entries.count
        state.entries.append(entry)
        state.indexById[entry.id] = index
        return .appended(entry)
    }

    private func upsertReminderLocked(
        _ state: inout State,
        entry incoming: ReminderEntry
    ) -> [TranscriptStoreEvent] {
        let entry = TranscriptEntry.reminder(incoming)
        if let index = state.indexById[entry.id] {
            state.entries[index] = entry
            return [.updated(id: entry.id, entry: entry)]
        }
        if let index = reminderIndexByRawID(incoming.reminderID, in: state) {
            let oldKey = state.entries[index].id
            state.entries[index] = entry
            state.indexById.removeValue(forKey: oldKey)
            state.indexById[entry.id] = index
            return [.updated(id: entry.id, entry: entry)]
        }
        return [appendLocked(&state, entry)]
    }

    private func upsertArtifactLocked(
        _ state: inout State,
        entry incoming: ArtifactEntry
    ) -> [TranscriptStoreEvent] {
        let entry = TranscriptEntry.artifact(incoming)
        if let index = state.indexById[entry.id] {
            state.entries[index] = entry
            return [.updated(id: entry.id, entry: entry)]
        }
        return [appendLocked(&state, entry)]
    }

    private func reminderIndexByRawID(_ reminderID: String, in state: State) -> Int? {
        guard !reminderID.isEmpty else { return nil }
        return state.entries.firstIndex { entry in
            guard case .reminder(let reminder) = entry else { return false }
            return reminder.reminderID == reminderID
        }
    }

    private func upsertSubagentSuspensionLocked(
        _ state: inout State,
        entry incoming: SubagentSuspensionEntry
    ) -> [TranscriptStoreEvent] {
        guard !incoming.handle.isEmpty else { return [] }
        let key = "subagent-suspension:\(incoming.handle)"
        if let index = state.indexById[key],
           case .subagentSuspension(var existing) = state.entries[index] {
            mergeSubagentSuspension(incoming, into: &existing)
            let updated = TranscriptEntry.subagentSuspension(existing)
            state.entries[index] = updated
            return [.updated(id: updated.id, entry: updated)]
        }
        return [appendLocked(&state, .subagentSuspension(incoming))]
    }

    private func removeEntryLocked(_ state: inout State, id: String) -> [TranscriptStoreEvent] {
        guard let index = state.indexById[id] else { return [] }
        state.entries.remove(at: index)
        rebuildIndexLocked(&state)
        return [.removed(id: id)]
    }

    private func rebuildIndexLocked(_ state: inout State) {
        state.indexById.removeAll(keepingCapacity: true)
        for (index, entry) in state.entries.enumerated() {
            state.indexById[entry.id] = index
        }
    }

    private func mutateAssistantTextLocked(
        _ state: inout State,
        id: UUID,
        body: (inout AssistantTextEntry) -> Void
    ) -> [TranscriptStoreEvent] {
        let key = "asst:\(id.uuidString)"
        guard let index = state.indexById[key],
              case .assistantText(var existing) = state.entries[index] else {
            return []
        }
        body(&existing)
        let updated = TranscriptEntry.assistantText(existing)
        state.entries[index] = updated
        return [.updated(id: updated.id, entry: updated)]
    }

    private func mutateThinkingLocked(
        _ state: inout State,
        id: UUID,
        body: (inout ThinkingEntry) -> Void
    ) -> [TranscriptStoreEvent] {
        let key = "think:\(id.uuidString)"
        guard let index = state.indexById[key],
              case .thinking(var existing) = state.entries[index] else {
            return []
        }
        body(&existing)
        let updated = TranscriptEntry.thinking(existing)
        state.entries[index] = updated
        return [.updated(id: updated.id, entry: updated)]
    }

    // swiftlint:disable:next function_parameter_count
    private func beginToolCallLocked(
        _ state: inout State,
        toolCallId: String,
        name: String,
        kind: ACPToolKind?,
        lifecycle: ToolCallLifecycle,
        startedAt: Date
    ) -> [TranscriptStoreEvent] {
        let key = "tool:\(toolCallId)"
        if let index = state.indexById[key],
           case .toolCall(var existing) = state.entries[index] {
            // Out-of-order: an update arrived first and pre-created the
            // entry. Promote name / kind / startedAt now if we have
            // better values than the placeholder, but never regress the
            // lifecycle (an update may have already moved the call to
            // `executing` or terminal before the initial event arrived).
            if existing.name.isEmpty || existing.name == toolCallId {
                existing.name = name
            }
            if existing.kind == nil, let kind {
                existing.kind = kind
            }
            // If the placeholder lifecycle is still the default
            // (`pendingExecution`) and we now have a more specific
            // lifecycle from the begin event, adopt it. Otherwise leave
            // the further-along lifecycle alone.
            if existing.lifecycle == .pendingExecution {
                existing.lifecycle = lifecycle
            }
            existing.instanceID = UUID()
            existing.startedAt = startedAt
            let updated = TranscriptEntry.toolCall(existing)
            state.entries[index] = updated
            return [.updated(id: updated.id, entry: updated)]
        }

        let entry = ToolCallEntry(
            id: toolCallId,
            name: name,
            kind: kind,
            lifecycle: lifecycle,
            startedAt: startedAt
        )
        return [appendLocked(&state, .toolCall(entry))]
    }

    private func updateToolCallLocked(
        _ state: inout State,
        toolCallId: String,
        patch: ToolCallPatch
    ) -> [TranscriptStoreEvent] {
        let key = "tool:\(toolCallId)"
        if let index = state.indexById[key],
           case .toolCall(var existing) = state.entries[index] {
            applyPatch(patch, to: &existing)
            let updated = TranscriptEntry.toolCall(existing)
            state.entries[index] = updated
            return [.updated(id: updated.id, entry: updated)]
        }

        // Out-of-order: synthesize a placeholder entry so the patch has
        // somewhere to land. The eventual `beginToolCall` (if it ever
        // arrives) will fill in the missing name / kind / startedAt.
        var placeholder = ToolCallEntry(
            id: toolCallId,
            name: patch.name ?? toolCallId,
            kind: patch.kind,
            lifecycle: patch.lifecycle ?? .pendingExecution,
            startedAt: Date()
        )
        applyPatch(patch, to: &placeholder)
        return [appendLocked(&state, .toolCall(placeholder))]
    }

    private func upsertCompositionRunLocked(
        _ state: inout State,
        entry incoming: CompositionRunEntry
    ) -> [TranscriptStoreEvent] {
        guard !incoming.runID.isEmpty else { return [] }
        let key = "composition:\(incoming.runID)"
        if let index = state.indexById[key],
           case .compositionRun(var existing) = state.entries[index] {
            mergeCompositionRun(incoming, into: &existing)
            let updated = TranscriptEntry.compositionRun(existing)
            state.entries[index] = updated
            return [.updated(id: updated.id, entry: updated)]
        }
        return [appendLocked(&state, .compositionRun(incoming))]
    }

    private func applyPatch(_ patch: ToolCallPatch, to entry: inout ToolCallEntry) {
        applyIdentityFields(patch, to: &entry)
        applyInputOutputFields(patch, to: &entry)
        applyTerminalFields(patch, to: &entry)
    }

    private func applyIdentityFields(_ patch: ToolCallPatch, to entry: inout ToolCallEntry) {
        if let name = patch.name { entry.name = name }
        if let title = patch.title { entry.title = title }
        if let kind = patch.kind { entry.kind = kind }
        if let executor = patch.executor { entry.executor = executor }
        if let lifecycle = patch.lifecycle { entry.lifecycle = lifecycle }
    }

    /// Harn can re-announce a call without its arguments (a twin `tool_call`
    /// with empty input). An empty update never erases arguments already known.
    static func mergedInput(_ existing: ACPValue?, _ incoming: ACPValue) -> ACPValue {
        let incomingIsEmpty: Bool
        switch incoming {
        case .null: incomingIsEmpty = true
        case .object(let fields): incomingIsEmpty = fields.isEmpty
        default: incomingIsEmpty = false
        }
        guard incomingIsEmpty, let existing else { return incoming }
        return existing
    }

    private func applyInputOutputFields(_ patch: ToolCallPatch, to entry: inout ToolCallEntry) {
        if let rawInput = patch.rawInput { entry.rawInput = Self.mergedInput(entry.rawInput, rawInput) }
        if let rawInputPartial = patch.rawInputPartial { entry.rawInputPartial = rawInputPartial }
        if patch.clearRawInputPartial { entry.rawInputPartial = nil }
        if let rawOutput = patch.rawOutput { entry.rawOutput = rawOutput }
    }

    private func applyTerminalFields(_ patch: ToolCallPatch, to entry: inout ToolCallEntry) {
        if let error = patch.error { entry.error = error }
        if patch.clearError { entry.error = nil }
        if let totalDurationMs = patch.totalDurationMs { entry.totalDurationMs = totalDurationMs }
        if let executionDurationMs = patch.executionDurationMs { entry.executionDurationMs = executionDurationMs }
        if let command = patch.command { entry.command = command }
        if patch.clearCommand { entry.command = nil }
        if let audit = patch.audit {
            entry.audit = mergedAudit(existing: entry.audit, incoming: audit)
        }
        if let endedAt = patch.endedAt { entry.endedAt = endedAt }
    }

    private func mergedAudit(existing: ToolCallAudit?, incoming: ToolCallAudit) -> ToolCallAudit {
        guard var merged = existing else { return incoming }
        if let summary = incoming.summary { merged.summary = summary }
        if let kind = incoming.kind { merged.kind = kind }
        if let consent = incoming.consentDecision { merged.consentDecision = consent }
        for layer in incoming.layers where !merged.layers.contains(layer) {
            merged.layers.append(layer)
        }
        return merged
    }

    private func mergeCompositionRun(
        _ incoming: CompositionRunEntry,
        into existing: inout CompositionRunEntry
    ) {
        if !incoming.language.isEmpty { existing.language = incoming.language }
        if !incoming.snippetHash.isEmpty { existing.snippetHash = incoming.snippetHash }
        if !incoming.bindingManifestHash.isEmpty {
            existing.bindingManifestHash = incoming.bindingManifestHash
        }
        if !incoming.requestedSideEffectCeiling.isEmpty {
            existing.requestedSideEffectCeiling = incoming.requestedSideEffectCeiling
        }
        existing.status = terminalDominantStatus(existing.status, incoming.status)
        if let stdout = incoming.stdout { existing.stdout = stdout }
        if let stderr = incoming.stderr { existing.stderr = stderr }
        if !incoming.artifacts.isEmpty { existing.artifacts = incoming.artifacts }
        if let result = incoming.result { existing.result = result }
        if let failureCategory = incoming.failureCategory {
            existing.failureCategory = failureCategory
        }
        if let error = incoming.error { existing.error = error }
        if let durationMs = incoming.durationMs { existing.durationMs = durationMs }
        if let metadata = incoming.metadata { existing.metadata = metadata }
        mergeCompositionChildren(incoming.children, into: &existing.children)
        existing.updatedAt = incoming.updatedAt
    }

    private func mergeSubagentSuspension(
        _ incoming: SubagentSuspensionEntry,
        into existing: inout SubagentSuspensionEntry
    ) {
        if let sessionId = nonEmpty(incoming.sessionId) { existing.sessionId = sessionId }
        if let workerName = nonEmpty(incoming.workerName) { existing.workerName = workerName }
        if let mode = nonEmpty(incoming.mode) { existing.mode = mode }
        if let reason = nonEmpty(incoming.reason) { existing.reason = reason }
        if let snapshotRef = nonEmpty(incoming.snapshotRef) { existing.snapshotRef = snapshotRef }
        if let status = nonEmpty(incoming.status) { existing.status = status }
        if let conditions = nonNull(incoming.conditions) { existing.conditions = conditions }
        if let autoResumeTrigger = nonNull(incoming.autoResumeTrigger) {
            existing.autoResumeTrigger = autoResumeTrigger
        }
        existing.state = incoming.state
        existing.createdAt = min(existing.createdAt, incoming.createdAt)
        existing.updatedAt = incoming.updatedAt
    }

    private func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }

    private func nonNull(_ value: ACPValue?) -> ACPValue? {
        guard let value else { return nil }
        if case .null = value { return nil }
        return value
    }

    private func terminalDominantStatus(
        _ existing: CompositionRunStatus,
        _ incoming: CompositionRunStatus
    ) -> CompositionRunStatus {
        if incoming == .failed || existing == .failed { return .failed }
        if incoming == .completed { return .completed }
        return existing
    }

    private func mergeCompositionChildren(
        _ incoming: [CompositionChildOperationEntry],
        into existing: inout [CompositionChildOperationEntry]
    ) {
        for child in incoming {
            if let index = existing.firstIndex(where: { sameCompositionChild($0, child) }) {
                mergeCompositionChild(child, into: &existing[index])
            } else {
                existing.append(child)
                existing.sort { $0.operationIndex < $1.operationIndex }
            }
        }
    }

    private func sameCompositionChild(
        _ lhs: CompositionChildOperationEntry,
        _ rhs: CompositionChildOperationEntry
    ) -> Bool {
        if !lhs.toolCallID.isEmpty, !rhs.toolCallID.isEmpty {
            return lhs.toolCallID == rhs.toolCallID
        }
        return lhs.operationIndex == rhs.operationIndex
    }

    private func mergeCompositionChild(
        _ incoming: CompositionChildOperationEntry,
        into existing: inout CompositionChildOperationEntry
    ) {
        if !incoming.toolCallID.isEmpty { existing.toolCallID = incoming.toolCallID }
        if !incoming.toolName.isEmpty { existing.toolName = incoming.toolName }
        if let annotationKind = incoming.annotationKind { existing.annotationKind = annotationKind }
        if !incoming.requestedSideEffectLevel.isEmpty {
            existing.requestedSideEffectLevel = incoming.requestedSideEffectLevel
        }
        if let policyContext = incoming.policyContext { existing.policyContext = policyContext }
        if let rawInput = incoming.rawInput { existing.rawInput = Self.mergedInput(existing.rawInput, rawInput) }
        if let status = incoming.status { existing.status = status }
        if let rawOutput = incoming.rawOutput { existing.rawOutput = rawOutput }
        if let error = incoming.error { existing.error = error }
        if let errorCategory = incoming.errorCategory { existing.errorCategory = errorCategory }
        if let executor = incoming.executor { existing.executor = executor }
        if let durationMs = incoming.durationMs { existing.durationMs = durationMs }
        if let executionDurationMs = incoming.executionDurationMs {
            existing.executionDurationMs = executionDurationMs
        }
    }

    // MARK: - Broadcast

    private func broadcast(_ event: TranscriptStoreEvent) {
        let continuations = mutex.withLock { state in
            Array(state.continuations.values)
        }
        for continuation in continuations {
            continuation.yield(event)
        }
    }
}

private extension TranscriptStore {
    /// Dispatch the less common transcript mutations without growing the main switch.
    private func applyAuditMutationLocked(_ state: inout State, _ mutation: TranscriptMutation) -> [TranscriptStoreEvent]? {
        switch mutation {
        case .appendSupervisionEvent(let event):
            return [appendLocked(&state, .supervisionEvent(event))]
        case .appendHandoffEvent(let event):
            return [appendLocked(&state, .handoffEvent(event))]
        case .appendChannelEmit(let entry):
            return upsertChannelEmitLocked(&state, entry: entry)
        case .appendChannelMatch(let entry):
            return upsertChannelMatchLocked(&state, entry: entry)
        case .appendDrainDecision(let entry):
            return upsertDrainDecisionLocked(&state, entry: entry)
        case .appendTranscriptProjection(let entry):
            return [appendLocked(&state, .transcriptProjection(entry))]
        case .appendTranscriptCompaction(let entry):
            return [appendLocked(&state, .transcriptCompaction(entry))]
        case .finishToolCallIfCurrent(let id, let instanceID, let lifecycle, let endedAt):
            guard let index = state.indexById["tool:\(id)"],
                  case .toolCall(let call) = state.entries[index],
                  call.instanceID == instanceID, !call.lifecycle.isTerminal else { return [] }
            var patch = ToolCallPatch(lifecycle: lifecycle, endedAt: endedAt)
            patch.clearRawInputPartial = true
            return updateToolCallLocked(&state, toolCallId: id, patch: patch)
        default:
            return nil
        }
    }
}

#if canImport(Combine)
extension TranscriptStore: ObservableObject {}
#endif

extension TranscriptStore {
    /// Count transcript messages before a tool call's first row. Harn's
    /// `session/truncate.keepFirst` keeps this many messages, so this is the
    /// restore point for conversation-only and combined restore modes.
    public func messageCount(beforeToolCall toolCallId: String) -> Int? {
        mutex.withLock { state in
            var count = 0
            for entry in state.entries {
                if case .toolCall(let toolCall) = entry,
                   toolCall.id == toolCallId {
                    return count
                }
                if entry.isHarnTranscriptMessage {
                    count += 1
                }
            }
            return nil
        }
    }
}

// MARK: - Channel + drain audit upserts

/// The append-with-dedupe handlers for the channel and drain audit
/// mutations live here so the main `TranscriptStore` body stays under
/// the SwiftLint type-body-length ceiling. Behaviour is identical to
/// the inline helpers used by the other entry kinds: existing entries
/// (identified by the compound key from `TranscriptEntry.id`) get
/// replaced in place; new ones are appended.
extension TranscriptStore {
    private func upsertChannelEmitLocked(
        _ state: inout State,
        entry incoming: ChannelEmitEntry
    ) -> [TranscriptStoreEvent] {
        guard !incoming.eventId.isEmpty else { return [] }
        let entry = TranscriptEntry.channelEmit(incoming)
        if let index = state.indexById[entry.id] {
            state.entries[index] = entry
            return [.updated(id: entry.id, entry: entry)]
        }
        return [appendLocked(&state, entry)]
    }

    private func upsertChannelMatchLocked(
        _ state: inout State,
        entry incoming: ChannelMatchEntry
    ) -> [TranscriptStoreEvent] {
        guard !incoming.eventId.isEmpty else { return [] }
        let entry = TranscriptEntry.channelMatch(incoming)
        if let index = state.indexById[entry.id] {
            state.entries[index] = entry
            return [.updated(id: entry.id, entry: entry)]
        }
        return [appendLocked(&state, entry)]
    }

    private func upsertDrainDecisionLocked(
        _ state: inout State,
        entry incoming: DrainDecisionEntry
    ) -> [TranscriptStoreEvent] {
        guard !incoming.pipelineId.isEmpty, !incoming.itemId.isEmpty else { return [] }
        let entry = TranscriptEntry.drainDecision(incoming)
        if let index = state.indexById[entry.id] {
            state.entries[index] = entry
            return [.updated(id: entry.id, entry: entry)]
        }
        return [appendLocked(&state, entry)]
    }
}

#if canImport(Combine)
private extension TranscriptStore {
    func scheduleObjectWillChange() {
        let shouldSchedule = mutex.withLock { state in
            guard !state.combineNotificationScheduled else { return false }
            state.combineNotificationScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mutex.withLock { $0.combineNotificationScheduled = false }
            self.objectWillChange.send()
        }
    }
}
#endif

private extension TranscriptEntry {
    var isHarnTranscriptMessage: Bool {
        switch self {
        case .userMessage, .assistantText:
            return true
        default:
            return false
        }
    }
}
