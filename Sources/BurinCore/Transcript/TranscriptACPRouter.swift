//
//  TranscriptACPRouter.swift
//  BurinCore
//
//  Maps canonical ACP `session/update` tool-call envelopes to
//  `TranscriptStore` mutations. Single ACP→transcript decoder shared by every Burin surface (CLI, TUI
//  bridge, GUI) so each surface only reads from `TranscriptStore` and never
//  re-translates raw ACP events.
//
//  Lifecycle mapping (harn event → TranscriptMutation):
//
//  `tool_call` envelope
//    parsing: true   → beginToolCall(.parsing)        [H3 candidate streaming]
//    otherwise       → beginToolCall(.pendingExecution)
//
//  `tool_call_update` envelope
//    status: pending,   parsing: true  → updateToolCall rawInputPartial, lifecycle .parsing
//    status: pending,   parsing: false → updateToolCall lifecycle .pendingExecution, rawInput
//    status: in_progress               → updateToolCall lifecycle .executing
//    status: completed                 → finishToolCall .completed + output fields (H1/H5)
//    status: failed, category: parse_aborted → finishToolCall .parseAborted   [H3 abort]
//    status: failed, other category   → finishToolCall .failed + error (H2)
//
//  All optional fields degrade gracefully when absent so older harn
//  binaries that don't ship H1–H5 fields still produce correct transitions.
//
//  Cross-platform: Foundation only. No Combine, no AppKit/SwiftUI.
//

import Foundation

/// Maps canonical ACP tool-call envelopes to `TranscriptStore` mutations.
///
/// One instance per agent session. Callers pass the already-merged
/// envelope dict — flat top-level fields merged with any nested
/// `content` / `update` object — following the same normalization
/// `HarnHostServer+SessionUpdate` performs before dispatching.
public final class TranscriptACPRouter {
    /// Backing store mutations are applied through this. Module-internal
    /// so extensions in sibling files (channel / drain decoders) can
    /// dispatch mutations without bouncing through a re-route helper.
    let store: TranscriptStore
    private struct ToolCallState {
        var calls: [String: UUID] = [:]
        var stopRequested = false
    }
    private let toolCalls = MutexBox(initialState: ToolCallState())

    public init(store: TranscriptStore) {
        self.store = store
    }

    /// Route a canonical `tool_call` or `tool_call_update` event.
    ///
    /// `updateType` must be `"tool_call"` or `"tool_call_update"`;
    /// any other value is a no-op so the caller can forward every
    /// `session/update` without filtering first.
    ///
    /// `envelope` is the merged field dict (top-level fields + any inlined
    /// `content` or `update.content` sibling object), normalised to the
    /// same flat shape `HarnHostServer+SessionUpdate` already produces.
    @discardableResult
    public func route(updateType: String, envelope: [String: ACPValue]) -> TranscriptEntry? {
        switch updateType {
        case "tool_call", "tool_call_update":
            routeToolCall(updateType: updateType, envelope: envelope)
            return nil
        case "channel_emit_receipt":
            return routeChannelEmit(envelope)
        case "channel_match_receipt":
            return routeChannelMatch(envelope)
        case "drain_decision":
            return routeDrainDecision(envelope)
        default:
            return nil
        }
    }

    private func routeToolCall(updateType: String, envelope: [String: ACPValue]) {
        toolCalls.withLock { state in
            let id = envelope["toolCallId"]?.stringValue ?? ""
            guard !state.stopRequested else { return }
            if updateType == "tool_call" {
                routeInitialToolCall(envelope)
            } else {
                routeToolCallUpdate(envelope)
            }
            if !id.isEmpty, let call = store.toolCall(for: id) { state.calls[id] = call.instanceID }
        }
    }

    /// Freeze this turn's events while the runtime handles the stop request.
    public func requestStop() {
        toolCalls.withLock { state in
            state.stopRequested = true
        }
    }

    /// Settle this turn's unfinished calls only after its runtime has returned.
    public func settleStoppedToolCalls() {
        toolCalls.withLock { state in
            guard state.stopRequested else { return }
            let now = Date()
            for (id, instanceID) in state.calls {
                store.apply(.finishToolCallIfCurrent(
                    toolCallId: id, instanceID: instanceID, lifecycle: .stopped, endedAt: now
                ))
            }
            state.calls.removeAll()
        }
    }

    /// Project the exact payload admitted by the session-update decoder.
    /// Wire namespaces and envelope precedence belong to that boundary.
    @discardableResult
    public func route(_ payload: HarnACPTypedSessionUpdate) -> TranscriptEntry? {
        switch payload {
        case .worker_update(let update):
            return routeWorkerUpdate(update.meta.harn)
        case .reminder_emitted(let update):
            guard let entry = Self.reminderEntry(from: update.meta.harn.reminder) else { return nil }
            store.apply(.upsertReminder(entry))
            return .reminder(entry)
        case .artifact(let update):
            guard let entry = ArtifactEntry(payload: update.meta.harn) else { return nil }
            store.apply(.upsertArtifact(entry))
            return .artifact(entry)
        case .handoff(let update):
            guard let entry = HandoffEventEntry(payload: update.meta.harn) else { return nil }
            store.apply(.appendHandoffEvent(entry))
            return .handoffEvent(entry)
        case .transcript_projected(let update):
            return routeTranscriptProjection(update.meta.harn)
        case .transcript_compacted(let update):
            return routeTranscriptCompaction(update.meta.harn)
        case .available_commands_update, .fs_watch, .hitl_request, .hitl_resolved, .inference_speed,
             .live_session_client, .log, .progress, .skill_activated, .skill_deactivated, .skill_narrow,
             .skill_scope_tools, .stance_transition, .state_update, .tool_search_query, .tool_search_result:
            return nil
        }
    }

    // MARK: - Initial tool_call

    private func routeInitialToolCall(_ envelope: [String: ACPValue]) {
        let toolCallId = envelope["toolCallId"]?.stringValue ?? ""
        guard !toolCallId.isEmpty else { return }

        let name = envelope["name"]?.stringValue
            ?? envelope["title"]?.stringValue
            ?? toolCallId
        let title = envelope["title"]?.stringValue
        let kind = envelope["kind"]?.stringValue.flatMap(ACPToolKind.init(rawValue:))
        let parsing = envelope["parsing"]?.boolValue ?? false
        let lifecycle: ToolCallLifecycle = parsing ? .parsing : .pendingExecution

        store.apply(.beginToolCall(
            toolCallId: toolCallId,
            name: name,
            kind: kind,
            lifecycle: lifecycle,
            startedAt: Date()
        ))

        // Accumulate any fields already present on the initial envelope.
        var patch = ToolCallPatch()
        if let title { patch.title = title }
        if let rawInput = envelope["rawInput"] {
            if parsing {
                // H3/H4: args still streaming — store as partial buffer.
                patch.rawInputPartial = rawInputText(rawInput)
            } else {
                patch.rawInput = rawInput
            }
        }
        if patchHasFields(patch) {
            store.apply(.updateToolCall(toolCallId: toolCallId, patch: patch))
        }
    }

    // MARK: - tool_call_update

    private func routeToolCallUpdate(_ envelope: [String: ACPValue]) {
        let toolCallId = envelope["toolCallId"]?.stringValue ?? ""
        guard !toolCallId.isEmpty else { return }
        let rawStatus = envelope["status"]?.stringValue
        if rawStatus == "completed" || rawStatus == "failed",
           Self.toolCallNotDispatched(envelope) {
            store.apply(.discardToolCall(toolCallId: toolCallId))
            return
        }
        switch rawStatus {
        case "pending":
            applyPendingToolCallUpdate(toolCallId: toolCallId, envelope: envelope)
        case "in_progress":
            store.apply(.updateToolCall(
                toolCallId: toolCallId,
                patch: ToolCallPatch(lifecycle: .executing)
            ))
        case "completed":
            applyCompletedToolCallUpdate(toolCallId: toolCallId, envelope: envelope)
        case "failed":
            applyFailedToolCallUpdate(toolCallId: toolCallId, envelope: envelope)
        default:
            applyUnknownStatusFallback(toolCallId: toolCallId, envelope: envelope)
        }
    }

    private func routeWorkerUpdate(_ worker: HarnACPWorkerUpdateMetaHarn) -> TranscriptEntry? {
        // Metadata is open JSON in Harn's contract. Only the documented
        // suspension detail is projected here; it cannot redefine identity
        // or lifecycle fields already owned by the generated worker payload.
        let metadata = worker.metadata.objectValue
        let suspension = metadata?["suspension"]?.objectValue
        let state: SubagentSuspensionEntry.State
        switch worker.event {
        case "WorkerSuspended":
            state = suspension?["initiator"]?.stringValue == "self_initiated" ? .parked : .suspended
        case "WorkerResumed": state = .resumed
        case "WorkerCancelled": state = .cancelled
        default: return nil
        }
        let reason = suspension?["reason"]?.stringValue.nilIfEmpty
            ?? (state == .parked ? "agent self-parked" : state == .suspended ? "suspended" : "")
        let createdAt = suspension?["suspended_at"]?.stringValue.flatMap(Self.parseISO8601Date)
            ?? metadata?["created_at"]?.stringValue.flatMap(Self.parseISO8601Date)
            ?? Date()
        let entry = SubagentSuspensionEntry(
            handle: worker.workerId,
            sessionId: metadata?["session_id"]?.stringValue,
            workerName: worker.workerName,
            mode: worker.workerMode,
            reason: reason,
            conditions: suspension?["conditions"],
            autoResumeTrigger: suspension?["auto_resume_trigger"],
            snapshotRef: suspension?["snapshot_ref"]?.stringValue.nilIfEmpty
                ?? metadata?["snapshot_path"]?.stringValue,
            status: worker.status,
            state: state,
            createdAt: createdAt,
            updatedAt: Date()
        )
        store.apply(.upsertSubagentSuspension(entry))
        return .subagentSuspension(entry)
    }

    public static func reminderEntry(
        from reminder: HarnACPReminderEmittedUpdateMetaHarnReminder
    ) -> ReminderEntry? {
        guard !reminder.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return ReminderEntry(
            reminderID: reminder.reminderId,
            body: reminder.body,
            tags: reminder.tags,
            source: reminder.source,
            roleHint: reminder.roleHint,
            renderedRole: reminder.renderedRole,
            ttlTurnsRemaining: reminder.ttlTurns
        )
    }

    private func applyPendingToolCallUpdate(toolCallId: String, envelope: [String: ACPValue]) {
        let parsing = envelope["parsing"]?.boolValue ?? false
        var patch = ToolCallPatch()
        if parsing {
            patch.lifecycle = .parsing
            if let rawInput = envelope["rawInput"] {
                patch.rawInputPartial = rawInputText(rawInput)
            } else if let partial = envelope["rawInputPartial"]?.stringValue {
                patch.rawInputPartial = partial
            }
        } else {
            patch.lifecycle = .pendingExecution
            if let rawInput = envelope["rawInput"] {
                patch.rawInput = rawInput
                patch.clearRawInputPartial = true
            }
        }
        store.apply(.updateToolCall(toolCallId: toolCallId, patch: patch))
    }

    private func applyCompletedToolCallUpdate(toolCallId: String, envelope: [String: ACPValue]) {
        var patch = ToolCallPatch()
        patch.rawOutput = envelope["rawOutput"]
        patch.totalDurationMs = uint64Value(envelope["totalDurationMs"])
            ?? uint64Value(envelope["durationMs"])
        patch.executionDurationMs = uint64Value(envelope["executionDurationMs"])
        patch.executor = decodeExecutor(envelope["executor"])
        patch.clearRawInputPartial = true
        patch.clearError = true
        if let rawInput = envelope["rawInput"] {
            patch.rawInput = rawInput
        }
        if let summary = decodeCommandSummary(from: envelope["rawOutput"]) {
            patch.command = summary
        }
        store.apply(.finishToolCall(
            toolCallId: toolCallId,
            lifecycle: .completed,
            endedAt: Date()
        ))
        // Apply supplemental fields via an additional update so
        // `finishToolCall` stamps `endedAt` atomically before the
        // output data arrives. Both mutations are synchronous so
        // subscribers see them in order.
        store.apply(.updateToolCall(toolCallId: toolCallId, patch: patch))
    }

    private func applyFailedToolCallUpdate(toolCallId: String, envelope: [String: ACPValue]) {
        let errorCategory = envelope["errorCategory"]?.stringValue
            ?? envelope["error_category"]?.stringValue
        if errorCategory == "parse_aborted" {
            // H3: a text-mode candidate was abandoned mid-stream.
            store.apply(.finishToolCall(
                toolCallId: toolCallId,
                lifecycle: .parseAborted,
                endedAt: Date()
            ))
            return
        }
        let errorMessage = envelope["error"]?.stringValue
            ?? envelope["message"]?.stringValue ?? "tool call failed"
        let error = ToolCallError(rawCategory: errorCategory, message: errorMessage)
        store.apply(.finishToolCall(
            toolCallId: toolCallId,
            lifecycle: .failed,
            endedAt: Date()
        ))
        var patch = ToolCallPatch(clearRawInputPartial: true, error: error)
        // A `run` tool may fail with a v2 envelope that still carries
        // status: "blocked" / "spawn_failed" / "timed_out" — preserve
        // that detail so renderers can show the policy reason rather
        // than a bare error chip.
        if let summary = decodeCommandSummary(from: envelope["rawOutput"]) {
            patch.command = summary
        }
        store.apply(.updateToolCall(toolCallId: toolCallId, patch: patch))
    }

    private func applyUnknownStatusFallback(toolCallId: String, envelope: [String: ACPValue]) {
        // Best-effort update with whatever fields are present so
        // partial information surfaces rather than being silently dropped.
        var patch = ToolCallPatch()
        if let rawInput = envelope["rawInput"] { patch.rawInput = rawInput }
        if let rawOutput = envelope["rawOutput"] { patch.rawOutput = rawOutput }
        if patchHasFields(patch) {
            store.apply(.updateToolCall(toolCallId: toolCallId, patch: patch))
        }
    }

    // MARK: - Helpers

    /// Whether Harn's dispatch receipt says this call never ran.
    ///
    /// The first typed receipt, top-level or under `rawOutput`, decides, and
    /// `deferred`, `skipped_after_blocking_result` and `resolved` have no tool
    /// effect. Any other disposition, or no receipt, is kept as an attempt.
    /// `pipeline-tests/fixtures/tool-batch-dispositions.json` is the one table
    /// of that projection: this predicate, the loop detector and the TUI are
    /// each tested against every case, and the engine test ties the table to
    /// Harn's typed enum.
    public static func toolCallNotDispatched(_ envelope: [String: ACPValue]) -> Bool {
        for receipt in [envelope["dispatch_receipt"], envelope["rawOutput"]?["dispatch_receipt"]] {
            guard let receipt = receipt?.objectValue,
                  receipt["schema"]?.stringValue == "harn.agent_tool_batch_disposition.v1" else {
                continue
            }
            let disposition = receipt["disposition"]?.stringValue
            return disposition == "deferred"
                || disposition == "skipped_after_blocking_result"
                || disposition == "resolved"
        }
        return false
    }

    /// Render a `rawInput` ACPValue as a compact string for the
    /// streaming-partial buffer. Used during the H3/H4 parsing phase
    /// where args are not yet finalized JSON.
    private func rawInputText(_ value: ACPValue) -> String {
        if case .string(let s) = value { return s }
        return value.displayString
    }

    /// Extract a UInt64 from an ACPValue that may carry int or double.
    private func uint64Value(_ value: ACPValue?) -> UInt64? {
        guard let value else { return nil }
        switch value {
        case .int(let i) where i >= 0: return UInt64(i)
        case .double(let d) where d >= 0: return UInt64(d)
        default: return nil
        }
    }

    /// Decode the `executor` field, which ships either as a bare string
    /// (`"harn_builtin"`) or as an object (`{"kind":"mcp_server","serverName":"linear"}`).
    private func decodeExecutor(_ value: ACPValue?) -> ACPToolExecutor? {
        guard let value else { return nil }
        switch value {
        case .string(let raw):
            switch raw {
            case "harn_builtin": return .harnBuiltin
            case "host_bridge": return .hostBridge
            case "provider_native": return .providerNative
            default: return .unknown(raw)
            }
        case .object(let obj):
            if obj["kind"]?.stringValue == "mcp_server",
               let serverName = obj["serverName"]?.stringValue {
                return .mcpServer(name: serverName)
            }
            return nil
        default:
            return nil
        }
    }

    /// `true` if any field on the patch is non-nil / non-default so we
    /// avoid a no-op `apply` that would still notify subscribers.
    private func patchHasFields(_ patch: ToolCallPatch) -> Bool {
        patch.name != nil
            || patch.title != nil
            || patch.kind != nil
            || patch.executor != nil
            || patch.lifecycle != nil
            || patch.rawInput != nil
            || patch.rawInputPartial != nil
            || patch.clearRawInputPartial
            || patch.rawOutput != nil
            || patch.error != nil
            || patch.clearError
            || patch.totalDurationMs != nil
            || patch.executionDurationMs != nil
            || patch.command != nil
            || patch.clearCommand
            || patch.endedAt != nil
    }

    // MARK: - Command runner v2 envelope

    /// Extract a `CommandLifecycleSummary` from a tool's `rawOutput`
    /// when it carries the Harn command-runner v2 shape (issue #823).
    ///
    /// Detection rule: any object whose value at `command_id` is a
    /// non-empty string. We deliberately don't gate on tool name so a
    /// future composite tool that wraps `run` and bubbles up the
    /// envelope still gets rich rendering, and so MCP servers that
    /// adopt the v2 shape over time get the same treatment for free.
    /// Returns `nil` for any other shape so non-`run` tool calls keep
    /// their plain JSON renderer.
    func decodeCommandSummary(from value: ACPValue?) -> CommandLifecycleSummary? {
        guard let value, case .object(let obj) = value else { return nil }
        guard let commandID = obj["command_id"]?.stringValue, !commandID.isEmpty else {
            return nil
        }
        let status = obj["status"]?.stringValue ?? ""
        let timedOut = obj["timed_out"]?.boolValue ?? false
        let killed = obj["killed"]?.boolValue ?? false
        let durationMs = uint64Value(obj["duration_ms"]) ?? uint64Value(obj["durationMs"])
        let inlinePreview = obj["inline_output"]?.stringValue
            ?? composeInlinePreview(stdout: obj["stdout"]?.stringValue,
                                     stderr: obj["stderr"]?.stringValue)
        let sandbox = obj["sandbox"]?.objectValue
        return CommandLifecycleSummary(
            status: status,
            commandID: commandID,
            auditID: obj["audit_id"]?.stringValue,
            pid: intValue(obj["pid"]),
            processGroupID: intValue(obj["process_group_id"]),
            handleID: nonEmptyString(obj["handle_id"]),
            startedAt: dateFromIsoString(obj["started_at"]?.stringValue),
            endedAt: dateFromIsoString(obj["ended_at"]?.stringValue),
            durationMs: durationMs,
            exitCode: intValue(obj["exit_code"]),
            signal: intValue(obj["signal"]),
            signalName: nonEmptyString(obj["signal_name"]) ?? obj["signal"]?.stringValue,
            timedOut: timedOut,
            killed: killed,
            displayCommand: composeDisplayCommand(obj),
            cwd: nonEmptyString(obj["cwd"]),
            shellID: nonEmptyString(obj["shell"]?.objectValue?["id"])
                ?? nonEmptyString(obj["shell_id"]),
            mode: nonEmptyString(obj["mode"]),
            outputPath: nonEmptyString(obj["output_path"]),
            stdoutPath: nonEmptyString(obj["stdout_path"]),
            stderrPath: nonEmptyString(obj["stderr_path"]),
            lineCount: intValue(obj["line_count"]),
            byteCount: intValue(obj["byte_count"]),
            outputSHA256: nonEmptyString(obj["output_sha256"]),
            inlinePreview: inlinePreview,
            sandboxKind: nonEmptyString(sandbox?["kind"]),
            sandboxEnforced: sandbox?["enforced"]?.boolValue
        )
    }

    /// Compose a display-friendly command string from the envelope's
    /// `command` (shell mode) or `argv` (argv mode), preferring whichever
    /// one is populated. Both can ride on the same envelope so we pick
    /// the one most useful for users to read.
    private func composeDisplayCommand(_ obj: [String: ACPValue]) -> String? {
        if let command = obj["command"]?.stringValue, !command.isEmpty {
            return command
        }
        if let argv = obj["argv"]?.arrayValue {
            let parts = argv.compactMap(\.stringValue)
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
        }
        return nil
    }

    /// Synthesize a small inline preview from stdout + stderr when the
    /// runner doesn't ship `inline_output`. We deliberately keep this
    /// short — if the full content is needed, callers read the artifact.
    private func composeInlinePreview(stdout: String?, stderr: String?) -> String? {
        let parts: [String] = [stdout, stderr].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n")
    }

    private func intValue(_ value: ACPValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    private func nonEmptyString(_ value: ACPValue?) -> String? {
        value?.stringValue.nilIfEmpty
    }

    /// ISO-8601 with fractional seconds matches `HarnHostServer`'s
    /// own `iso8601String(_:)` formatter; fall back to plain
    /// `.withInternetDateTime` so envelopes coming from harn-hostlib
    /// (whole-second precision) still parse.
    private func dateFromIsoString(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}
