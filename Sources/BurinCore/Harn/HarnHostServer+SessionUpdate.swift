//
//  HarnHostServer+SessionUpdate.swift
//  BurinCore
//
//  `session/update` dispatch: routes canonical ACP SessionUpdate
//  variants to `TranscriptACPRouter` (tool calls) and `AgentDelegate`
//  (all other events). Lives in an extension so the main
//  `HarnHostServer` type body stays under the SwiftLint 500-line ceiling.
//
//  Canonical `tool_call` / `tool_call_update` is the sole tool-call
//  wire format handled here.
//

import Foundation

extension HarnHostServer {
    /// Append a single role-tagged message to the registered session's
    /// transcript snapshot. No-op when `harnSessionId` is unset.
    func recordTranscriptEntry(role: String, content: String) {
        guard let sessionId = harnSessionId, !content.isEmpty else { return }
        let message = ["role": role, "content": content]
        HarnSessionRegistryAccess.enqueueTranscriptAppend(id: sessionId, message: message)
    }

    func handleSessionUpdate(params: ACPValue?) {
        guard let obj = params?.objectValue else { return }

        // Formats:
        // Flat:   {"sessionUpdate": "agent_message_chunk", "content": {...}}
        // Nested: {"sessionId": "...", "update": {"sessionUpdate": "tool_call", "content": {...}}}
        let inner = obj["update"]?.objectValue
        let updateType = obj["sessionUpdate"]?.stringValue
            ?? inner?["sessionUpdate"]?.stringValue
            ?? inner?["type"]?.stringValue ?? ""
        let update = inner ?? obj
        let contentValue = update["content"]
        let text = sessionUpdateText(updateType: updateType, contentValue: contentValue, update: update, root: obj)

        // Any event other than a chunk terminates the current assistant turn
        // for transcript purposes — flush before handling so tool calls /
        // warnings / plans appear after the assistant's text in order.
        if updateType != "agent_message_chunk", updateType != "agent_thought_chunk" {
            flushPendingAssistantTranscript()
        }

        // Harn's own extensions pass through the generated contract exactly
        // once, before any product decoder sees them. A kind with first-class
        // identity is read off the typed payload here and projected into the
        // transcript without decoding its envelope again. An advertised kind that broke
        // its contract is reported, not rendered with the missing part blank.
        switch HarnSessionUpdatePayload.decode(update) {
        case .typed(let payload):
            if dispatchTypedSessionUpdate(payload) {
                return
            }
        case .refused(let reason):
            reportRefusedSessionUpdate(kind: updateType, reason: reason)
            return
        case .unmodeled:
            break
        }
        if dispatchCoreSessionUpdate(
            updateType: updateType,
            obj: obj,
            inner: inner,
            text: text
        ) {
            return
        }
        if dispatchLifecycleSessionUpdate(updateType: updateType, obj: obj, inner: inner) {
            return
        }
        if !text.isEmpty {
            pipelineBridge.mutateWarningFromHost(text, source: .host)
            delegate.agentDidReceiveWarning(text)
            recordTranscriptEntry(role: "system", content: text)
        }
    }

    // swiftlint:disable cyclomatic_complexity
    /// Route the Harn extensions whose product handling reads identity
    /// fields. Transcript projections receive this same decoded value.
    private func dispatchTypedSessionUpdate(_ payload: HarnACPTypedSessionUpdate) -> Bool {
        let entry = transcriptRouter?.route(payload)
        switch payload {
        case .log(let update):
            handleLog(update.meta.harn)
        case .progress(let update):
            handleProgress(update.meta.harn)
        case .worker_update(let update):
            handleWorker(update.meta.harn)
        case .reminder_emitted(let update):
            handleTypedTranscriptEntry(entry ?? TranscriptACPRouter.reminderEntry(
                from: update.meta.harn.reminder
            ).map(TranscriptEntry.reminder))
        case .handoff(let update):
            handleTypedTranscriptEntry(entry ?? HandoffEventEntry(
                payload: update.meta.harn
            ).map(TranscriptEntry.handoffEvent))
        case .artifact, .transcript_projected, .transcript_compacted:
            handleTypedTranscriptEntry(entry)
        case .skill_activated(let update):
            let skill = update.meta.harn
            guard !skill.skillName.isEmpty, skill.iteration >= 0 else { return true }
            delegate.agentSkillActivated(
                name: skill.skillName,
                iteration: skill.iteration,
                reason: skill.reason
            )
        case .skill_deactivated(let update):
            let skill = update.meta.harn
            guard !skill.skillName.isEmpty else { return true }
            delegate.agentSkillDeactivated(name: skill.skillName, iteration: skill.iteration ?? 0)
        case .skill_scope_tools(let update):
            let skill = update.meta.harn
            guard !skill.skillName.isEmpty else { return true }
            delegate.agentSkillScopeTools(
                skillName: skill.skillName,
                allowedTools: skill.allowedTools
            )
        case .tool_search_query(let update):
            let search = update.meta.harn
            delegate.agentToolSearchQuery(
                query: toolSearchQueryText(search.query),
                strategy: search.strategy,
                mode: search.mode
            )
        case .tool_search_result(let update):
            let search = update.meta.harn
            delegate.agentToolSearchResult(
                promoted: search.promoted.compactMap { $0.stringValue },
                strategy: search.strategy,
                mode: search.mode
            )
        case .state_update:
            // The VM bridge owns turn state; the update has no transcript entry.
            return true
        case .inference_speed(let update):
            delegate.agentDidMeasureInferenceSpeed(update.meta.harn)
        case .available_commands_update, .fs_watch, .hitl_request,
             .hitl_resolved, .live_session_client, .skill_narrow, .stance_transition:
            return false
        }
        return true
    }
    // swiftlint:enable cyclomatic_complexity

    /// Surface a Harn extension that failed its own contract as a transcript
    /// notice. Rendering the update anyway would show a worker, skill, or
    /// artifact with an identity Harn never supplied; dropping it would hide a
    /// protocol defect. Code `harn-session-update-contract` keys the notice so
    /// diagnostics can count it.
    private func reportRefusedSessionUpdate(kind: String, reason: String) {
        let text = "Harn sent a `\(kind)` update that does not match its published contract: \(reason)"
        writeToStandardError("[warn] \(text)\n")
        delegate.agentDidReceiveNotice(TranscriptNotice(
            text: text,
            level: .warn,
            code: "harn-session-update-contract"
        ))
    }

    /// The query is pipeline-supplied JSON the contract leaves open: an object
    /// carrying the user's text under `query` or `q`, or the bare string.
    private func toolSearchQueryText(_ query: ACPValue) -> String {
        query["query"]?.stringValue ?? query["q"]?.stringValue ?? query.stringValue ?? ""
    }

    private func handleLog(_ log: HarnACPLogUpdateMetaHarn) {
        guard !log.message.isEmpty else { return }
        writeToStandardError("[\(log.level)] \(log.message)\n")
        // Warnings and errors earn a transcript row, as they do in the TUI.
        // Harn stamps the diagnostic code in `fields.code`; it is read there
        // rather than off the front of the message because the code is the
        // structured field and the message is prose Harn may reword.
        guard let noticeLevel = TranscriptNoticeLevel.needingAttention(log.level) else { return }
        let code = log.fields?["code"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        delegate.agentDidReceiveNotice(TranscriptNotice(
            text: "[\(noticeLevel.rawValue)] \(log.message)",
            level: noticeLevel,
            code: code
        ))
    }

    /// The label a turn starts with; preparation hands the status line back to it.
    public static let turnRunningDescription = "Thinking..."

    /// Harn's host-bookkeeping progress phases. Their message is a builtin name
    /// and a status ("safe_text_patch: applied"); the edit row and the pending
    /// change bar already show the same fact in product words, so they never
    /// replace what the status line says.
    static let bookkeepingProgressPhases: Set<String> = ["safe_text_patch", "fs_staging"]

    private func handleProgress(_ progress: HarnACPProgressUpdateMetaHarn) {
        handleProgress(message: progress.message, phase: progress.phase, data: progress.data,
                       current: progress.progress, total: progress.total)
    }

    func handleProgress(message: String, phase: String, data: HarnACPValue? = nil,
                        current: Int? = nil, total: Int? = nil) {
        guard !Self.bookkeepingProgressPhases.contains(phase) else { return }
        // Module preparation is a phase with an end. Harn reports `completed`
        // once the pipeline starts running; keeping its label until the next
        // unrelated progress frame leaves "Modules prepared" on screen for the
        // whole turn.
        let preparationCompleted = phase == "module_preparation"
            && data?.objectValue?["state"]?.stringValue == "completed"
        pipelineBridge.pipelineDidProgress(
            description: preparationCompleted
                ? Self.turnRunningDescription
                : (message.isEmpty ? phase : message),
            current: current,
            total: total
        )
    }

    private func handleWorker(_ worker: HarnACPWorkerUpdateMetaHarn) {
        guard !worker.workerId.isEmpty, !worker.event.isEmpty, !worker.status.isEmpty else {
            return
        }
        var metadata = acpObjectToDict(worker.metadata.objectValue)
        if metadata["task"] == nil, let task = worker.workerTask {
            metadata["task"] = task
        }
        if metadata["worker_mode"] == nil, let mode = worker.workerMode {
            metadata["worker_mode"] = mode
        }
        if metadata["event"] == nil {
            metadata["event"] = worker.event
        }
        if metadata["terminal"] == nil {
            metadata["terminal"] = worker.terminal
        }
        if metadata["audit"] == nil, let audit = worker.audit {
            metadata["audit"] = acpValueToAny(audit)
        }
        pipelineBridge.recordWorkerUpdate(
            workerId: worker.workerId,
            workerName: worker.workerName ?? worker.workerId,
            status: worker.status,
            script: worker.workerMode,
            metadata: metadata
        )
    }

    private func dispatchCoreSessionUpdate(
        updateType: String,
        obj: [String: ACPValue],
        inner: [String: ACPValue]?,
        text: String
    ) -> Bool {
        switch updateType {
        case "agent_message_chunk", "agent_thought_chunk":
            handleChunkUpdate(updateType: updateType, text: text, historyAnchor: historyAnchor(obj: obj, inner: inner))
        case "user_message":
            handleUserMessageUpdate(obj: obj, inner: inner)
        case "tool_call", "tool_call_update":
            handleToolCallUpdate(updateType: updateType, obj: obj, inner: inner)
        case "plan":
            handlePlanUpdate(obj: obj, inner: inner)
        default:
            return false
        }
        return true
    }

    private func dispatchLifecycleSessionUpdate(
        updateType: String,
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) -> Bool {
        switch updateType {
        case "channel_emit_receipt":
            handleChannelEmitReceipt(obj: obj, inner: inner)
        case "channel_match_receipt":
            handleChannelMatchReceipt(obj: obj, inner: inner)
        case "drain_decision":
            handleDrainDecisionUpdate(obj: obj, inner: inner)
        case "pre_finish", "pre_drain", "on_unsettled_detected":
            handlePreDrainWarning(obj: obj, inner: inner)
        default:
            return false
        }
        return true
    }

    private func handleTypedTranscriptEntry(_ entry: TranscriptEntry?) {
        switch entry {
        case .reminder(let reminder):
            delegate.agentDidEmitReminder(reminder)
            recordTranscriptEntry(role: "reminder", content: reminder.body)
        case .artifact(let artifact):
            delegate.agentDidEmitArtifact(artifact)
            recordTranscriptEntry(role: "artifact", content: artifact.title ?? artifact.kind.rawValue)
        case .handoffEvent(let event):
            delegate.agentDidReceiveHandoff(event)
            recordTranscriptEntry(role: "handoff", content: event.handoff.transcriptSummary)
        case .transcriptProjection(let projection):
            recordTranscriptEntry(
                role: "projection",
                content: "\(projection.policy) \(projection.prefixHash) kept \(projection.keptCount) dropped \(projection.droppedCount)"
            )
        case .transcriptCompaction(let compaction):
            let applied = compaction.divergentAppliedStrategy.map { " applied \($0)" } ?? ""
            recordTranscriptEntry(
                role: "compaction",
                content: "\(compaction.strategy)\(applied) \(compaction.mode) archived \(compaction.archivedMessages)"
            )
        default:
            break
        }
    }

    /// Handle `session/update` with `sessionUpdate == "user_message"`.
    ///
    /// When a steered message lands, Harn emits this update with the
    /// `messageId` the host sent on its `session/prompt` steer. Burin may
    /// already have appended an
    /// optimistic local user bubble, so delivery should not duplicate the
    /// transcript turn.
    ///
    /// This intentionally stops the update from falling through to the
    /// default branch, where user content would be surfaced as a host
    /// warning.
    private func handleUserMessageUpdate(obj: [String: ACPValue], inner: [String: ACPValue]?) {
        // Pull the agent-owned messageId off either the flat or nested
        // session/update shape that Harn emits. When it's missing
        // (older agent stub or malformed payload) the delivery flows
        // through without UI reconciliation — the optimistic bubble
        // stays in its `.pending` state until the user explicitly
        // moves on.
        let messageId =
            obj["messageId"]?.stringValue
            ?? inner?["messageId"]?.stringValue
            ?? obj["message_id"]?.stringValue
            ?? inner?["message_id"]?.stringValue
        guard let messageId, !messageId.isEmpty else { return }
        // Surface rendered content when Harn includes it, so hosts that
        // hadn't already appended an optimistic bubble (e.g. crash
        // recovery) can render the delivered message in-line.
        let content = injectedUserContentText(from: obj["content"])
            ?? injectedUserContentText(from: inner?["content"])
        delegate.agentDidDeliverInjectedUserMessage(messageId: messageId, content: content)
        if let anchor = historyAnchor(obj: obj, inner: inner) {
            delegate.agentDidBindUserHistoryAnchor(anchor, messageId: messageId)
        }
    }

    private func injectedUserContentText(from value: ACPValue?) -> String? {
        guard let value else { return nil }
        if let string = value.stringValue {
            return string
        }
        guard let blocks = value.arrayValue else { return nil }
        let rendered = blocks.compactMap { block -> String? in
            guard let object = block.objectValue,
                  let type = object["type"]?.stringValue else {
                return nil
            }
            if type == "text" {
                return object["text"]?.stringValue
            }
            if type == "resource_link" {
                return object["uri"]?.stringValue
            }
            if type == "resource" {
                return object["uri"]?.stringValue
                    ?? object["resource"]?.objectValue?["uri"]?.stringValue
                    ?? object["resource"]?.objectValue?["name"]?.stringValue
            }
            return nil
        }.joined()
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func historyAnchor(obj: [String: ACPValue], inner: [String: ACPValue]?) -> HarnHistoryAnchor? {
        guard let sessionId = obj["sessionId"]?.stringValue,
              let data = try? JSONEncoder().encode(ACPValue.object(inner ?? obj)),
              let update = try? JSONDecoder().decode(HarnACPSessionUpdateEnvelope.self, from: data),
              let sourceEventId = update.historySourceEventId else { return nil }
        return HarnHistoryAnchor(sessionId: sessionId, sourceEventId: sourceEventId)
    }

    private func handleChunkUpdate(updateType: String, text: String, historyAnchor: HarnHistoryAnchor?) {
        guard !text.isEmpty else { return }
        if updateType == "agent_thought_chunk" {
            appendThoughtChunk(text)
        } else {
            appendAssistantMessageChunk(text, historyAnchor: historyAnchor)
        }
    }

    private func handlePlanUpdate(obj: [String: ACPValue], inner: [String: ACPValue]?) {
        // Canonical ACP plan variant — reserved for future UI surface.
        // Treated as a structured warning for now so plans still
        // surface in the transcript when emitted.
        if let plan = obj["plan"] ?? inner?["plan"],
           case .array = plan {
            let rendered = "[plan] \(plan.displayString)"
            delegate.agentDidReceiveWarning(rendered)
            recordTranscriptEntry(role: "system", content: rendered)
        }
    }

    private func firstObject(in objects: [[String: ACPValue]?], key: String) -> [String: ACPValue]? {
        for object in objects {
            if let value = object?[key]?.objectValue {
                return value
            }
        }
        return nil
    }

    private func handleChannelEmitReceipt(
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) {
        var envelope = mergedSessionUpdateEnvelope(obj: obj, inner: inner)
        if envelope["sessionUpdate"] == nil {
            envelope["sessionUpdate"] = .string("channel_emit_receipt")
        }
        transcriptRouter?.route(updateType: "channel_emit_receipt", envelope: envelope)
        guard let receipt = ChannelEmitReceipt.decode(fromSessionUpdate: envelope) else {
            return
        }
        delegate.agentDidObserveChannelEmit(receipt)
    }

    private func handleChannelMatchReceipt(
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) {
        var envelope = mergedSessionUpdateEnvelope(obj: obj, inner: inner)
        if envelope["sessionUpdate"] == nil {
            envelope["sessionUpdate"] = .string("channel_match_receipt")
        }
        transcriptRouter?.route(updateType: "channel_match_receipt", envelope: envelope)
        guard let receipt = ChannelMatchReceipt.decode(fromSessionUpdate: envelope) else {
            return
        }
        delegate.agentDidObserveChannelMatch(receipt)
    }

    private func handleDrainDecisionUpdate(
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) {
        var envelope = mergedSessionUpdateEnvelope(obj: obj, inner: inner)
        if envelope["sessionUpdate"] == nil {
            envelope["sessionUpdate"] = .string("drain_decision")
        }
        transcriptRouter?.route(updateType: "drain_decision", envelope: envelope)
        guard let decision = DrainDecision.decode(fromSessionUpdate: envelope) else {
            return
        }
        delegate.agentDidObserveDrainDecision(decision)
    }

    private func handlePreDrainWarning(
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) {
        let update = inner ?? obj
        let content = update["content"]?.objectValue
        let meta = harnMeta(in: update)
        let candidates = [meta, content, update, obj]
        guard let message = renderPreDrainWarning(candidates: candidates) else {
            return
        }
        pipelineBridge.mutateWarningFromHost(message, source: .host)
        delegate.agentDidReceiveWarning(message)
        recordTranscriptEntry(role: "system", content: message)
    }

    private func renderPreDrainWarning(candidates: [[String: ACPValue]?]) -> String? {
        let state = firstObject(
            in: candidates,
            keys: ["unsettled", "unsettled_state", "unsettledState", "state"]
        )
        let stateCount = unsettledCount(in: state)
        let itemListCount = unsettledCount(in: firstValue(
            in: candidates,
            keys: ["items", "unsettled_items", "unsettledItems"]
        ))
        let count = stateCount > 0 ? stateCount : itemListCount
        guard count > 0 else { return nil }
        let pipelineId = firstString(in: candidates, keys: ["pipeline_id", "pipelineId"])
            ?? "current pipeline"
        let noun = count == 1 ? "item" : "items"
        return "Pre-finish drain warning: \(pipelineId) has \(count) unsettled \(noun)."
    }

    private func unsettledCount(in object: [String: ACPValue]?) -> Int {
        guard let object else { return 0 }
        let keys = [
            "suspended_subagents", "suspendedSubagents",
            "queued_triggers", "queuedTriggers",
            "partial_handoffs", "partialHandoffs",
            "in_flight_llm_calls", "inFlightLlmCalls",
            "pool_pending_tasks", "poolPendingTasks"
        ]
        return keys.reduce(0) { total, key in
            total + unsettledCount(in: object[key])
        }
    }

    private func unsettledCount(in value: ACPValue?) -> Int {
        guard let value else { return 0 }
        if let count = value.intValue {
            return max(0, count)
        }
        if let array = value.arrayValue {
            return array.count
        }
        if let object = value.objectValue {
            if let count = object["count"]?.intValue {
                return max(0, count)
            }
            if let items = object["items"]?.arrayValue {
                return items.count
            }
            return object.isEmpty ? 0 : object.count
        }
        return 0
    }

    /// Routes a canonical `tool_call` or `tool_call_update` envelope.
    ///
    /// The merged envelope is forwarded to `TranscriptACPRouter`, which
    /// applies the corresponding `TranscriptMutation` to `transcriptStore`.
    private func handleToolCallUpdate(
        updateType: String,
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) {
        // Merge flat top-level fields with any nested content / update
        // siblings so the router sees a single normalised dict.
        var envelope = mergedSessionUpdateEnvelope(obj: obj, inner: inner)
        // A refusal's typed category and reason ride only in the lifecycle meta.
        if let lifecycle = toolLifecycleMeta(in: envelope) {
            if envelope["errorCategory"] == nil, let category = lifecycle.errorCategory {
                envelope["errorCategory"] = .string(category.rawValue)
            }
            if envelope["error"] == nil, let error = lifecycle.error {
                envelope["error"] = .string(error)
            }
        }

        transcriptRouter?.route(updateType: updateType, envelope: envelope)

        // Mirror a compact label into the Harn-session transcript snapshot
        // used by the IDE Sessions pane.
        let toolCallId = envelope["toolCallId"]?.stringValue ?? ""
        let displayName = envelope["title"]?.stringValue
            ?? envelope["name"]?.stringValue
            ?? (toolCallId.isEmpty ? "tool" : toolCallId)
        let status = envelope["status"]?.stringValue ?? (updateType == "tool_call" ? "pending" : "")
        if updateType == "tool_call", !toolCallId.isEmpty {
            delegate.agentDidStartToolCall(id: toolCallId, name: displayName, nodeId: UUID())
        }
        if updateType == "tool_call_update", !toolCallId.isEmpty,
           ["completed", "failed", "cancelled"].contains(status) {
            let delegate = delegate
            Task { await delegate.agentReleaseCardApproval(toolCallId: toolCallId) }
        }
        if updateType == "tool_call_update",
           status == "completed" || status == "failed",
           !TranscriptACPRouter.toolCallNotDispatched(envelope) {
            recordTranscriptEntry(role: "tool", content: "\(displayName) (\(status))")
        }
    }

    private func mergedSessionUpdateEnvelope(
        obj: [String: ACPValue],
        inner: [String: ACPValue]?
    ) -> [String: ACPValue] {
        var envelope: [String: ACPValue] = [:]
        if let inner { envelope.merge(inner) { _, new in new } }
        envelope.merge(obj) { _, new in new }
        return envelope
    }

    // MARK: - Skills & Tool Vault

    private func sessionUpdateText(
        updateType: String,
        contentValue: ACPValue?,
        update: [String: ACPValue],
        root: [String: ACPValue]
    ) -> String {
        let content = contentValue?.objectValue
        if updateType == "agent_message_chunk" {
            let contentMeta = harnMeta(in: content)
            if let visible = firstString(
                in: [contentMeta, content],
                keys: ["visible_delta", "visible_text"]
            ) {
                return visible
            }
        }
        return content?["text"]?.stringValue
            ?? contentValue?.stringValue
            ?? update["text"]?.stringValue
            ?? root["text"]?.stringValue
            ?? ""
    }

    private func harnMeta(in object: [String: ACPValue]?) -> [String: ACPValue]? {
        object?["_meta"]?["harn"]?.objectValue
    }

    private func toolLifecycleMeta(in envelope: [String: ACPValue]) -> HarnToolLifecycleMeta? {
        guard let meta = harnMeta(in: envelope),
              let data = try? JSONEncoder().encode(ACPValue.object(meta)) else { return nil }
        return try? JSONDecoder().decode(HarnToolLifecycleMeta.self, from: data)
    }

    private func firstString(in objects: [[String: ACPValue]?], keys: [String]) -> String? {
        for object in objects {
            guard let object else { continue }
            for key in keys {
                if let value = object[key]?.stringValue, !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private func firstInt(in objects: [[String: ACPValue]?], keys: [String]) -> Int? {
        firstValue(in: objects, keys: keys)?.intValue
    }

    private func firstObject(
        in objects: [[String: ACPValue]?],
        keys: [String]
    ) -> [String: ACPValue]? {
        firstValue(in: objects, keys: keys)?.objectValue
    }

    private func firstValue(in objects: [[String: ACPValue]?], keys: [String]) -> ACPValue? {
        for object in objects {
            guard let object else { continue }
            for key in keys {
                if let value = object[key] {
                    return value
                }
            }
        }
        return nil
    }

}
