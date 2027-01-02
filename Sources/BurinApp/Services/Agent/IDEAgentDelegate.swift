//
//  IDEAgentDelegate.swift
//  burin
//
//  Bridges AgentDelegate protocol to ConversationTree,
//  routing Harn pipeline events to the SwiftUI conversation UI.
//  Uses DispatchQueue.main.async to safely access @MainActor tree.
//

import Foundation
import AppKit
import os
import BurinCore

/// One guidance announcement per pane transcript, shared by its turn delegates.
///
/// Every path that starts a different transcript (`/clear`, a new chat,
/// switching to a saved conversation) runs `clearConversation()`, which calls
/// `reset()`. The tracker is deliberately not keyed by a conversation ID: an
/// unsaved pane has none and would fall back to each turn's Harn session ID,
/// and the first save assigns one mid-transcript. Both re-announced.
final class GuidanceNoticeTracker: Sendable {
    private let announced = MutexBox<Bool>(initialState: false)

    func claim() -> Bool {
        announced.withLock { announced in
            guard !announced else { return false }
            announced = true
            return true
        }
    }

    func reset() {
        announced.withLock { $0 = false }
    }
}

final class IDEAgentDelegate: AgentDelegate {
    private static let streamingFlushInterval: TimeInterval = 0.05

    private let tree: ConversationTree
    private let logger = Logger(subsystem: "com.burin.code", category: "IDEAgentDelegate")

    /// Mutable state touched from two isolation domains: the agent loop calls
    /// this delegate from a background executor, while `pipelineBridge` is
    /// assigned from @MainActor setup code. Holding both behind a `MutexBox`
    /// makes the delegate genuinely (compiler-checked) `Sendable` — no
    /// class-level `@unchecked`.
    private struct State {
        weak var manager: ConversationManager?
        var pipelineBridge: HarnPipelineBridge?
        var injectedAutomationStreamingBurst = false
        /// The line that follows the reply of a finished turn whose changes
        /// were not checked, or did not pass.
        var finishNotice: ChatEntry?
    }
    private let state = MutexBox(initialState: State())
    private let guidanceNoticeTracker: GuidanceNoticeTracker
    private let streamingBuffer = StreamingPresentationBuffer()
    private let automationStreamingBurstCount: Int
    private let historyContext: ChatHistoryService.BindingContext?
    private let ownerDraft: UUID?
    private let ownerGeneration: UUID?
    private let conversationLogService: ConversationLogService
    private let conversationLogContext: ConversationLogService.BindingContext?
    private let initialLogEntryIDs: Set<UUID>
    /// The model this turn runs on, also after the person picks another.
    private let model: LLMModel

    /// Weak back-reference to the owning conversation manager.
    private var manager: ConversationManager? { state.withLock { $0.manager } }

    @MainActor convenience init(
        manager: ConversationManager,
        historyContext: ChatHistoryService.BindingContext? = nil,
        conversationLogService: ConversationLogService = .shared
    ) {
        self.init(
            tree: manager.tree, manager: manager, historyContext: historyContext,
            conversationLogService: conversationLogService,
            conversationLogContext: manager.conversationLogBinding(service: conversationLogService),
            guidanceNoticeTracker: manager.guidanceNoticeTracker
        )
    }

    /// Pipeline bridge for recording call spans into the trace.
    var pipelineBridge: HarnPipelineBridge? {
        get { state.withLock { $0.pipelineBridge } }
        set { state.withLock { $0.pipelineBridge = newValue } }
    }

    @MainActor init(
        tree: ConversationTree,
        manager: ConversationManager? = nil,
        historyContext: ChatHistoryService.BindingContext? = nil,
        conversationLogService: ConversationLogService = .shared,
        conversationLogContext: ConversationLogService.BindingContext? = nil,
        guidanceNoticeTracker: GuidanceNoticeTracker = GuidanceNoticeTracker(),
        automationStreamingBurstCount: Int = EditorAutomationSettings.syntheticStreamingBurst
            ? EditorAutomationSettings.syntheticStreamingBurstCount
            : 0
    ) {
        self.tree = tree
        self.historyContext = historyContext
        self.conversationLogService = conversationLogService
        self.conversationLogContext = conversationLogContext
        initialLogEntryIDs = Set(tree.nodes.keys)
        model = ModelRegistry.shared.selectedModel
        ownerDraft = manager?.draftConversationID
        ownerGeneration = manager?.executionGeneration
        self.guidanceNoticeTracker = guidanceNoticeTracker
        self.automationStreamingBurstCount = max(0, automationStreamingBurstCount)
        state.withLock { $0.manager = manager }
        manager?.runtimeState.activePresentationDelegate = self
    }

    @MainActor private var ownsTurn: Bool {
        guard let ownerDraft, let ownerGeneration else { return true }
        guard let manager else { return false }
        return manager.draftConversationID == ownerDraft && manager.executionGeneration == ownerGeneration
    }

    private func enqueueUpdate(_ update: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { [self] in
            guard ownsTurn else { return }
            update()
        }
    }

    // MARK: - Node creation

    func agentDidCreateTextNode() -> UUID {
        var entry = ChatEntry(kind: .assistantText, text: "", isStreaming: true)
        entry.origin = .system
        entry.stream = .conversation
        let nodeId = entry.id
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
            self?.flushPendingStreamingUpdates()
        }
        injectAutomationStreamingBurstIfNeeded(nodeId: nodeId)
        return nodeId
    }

    func agentDidCreateThinkingNode(initialText: String) -> UUID {
        var entry = ChatEntry(kind: .thinkingStep, text: initialText, isStreaming: true)
        entry.isInternalStep = true
        entry.origin = .system
        entry.stream = .internalDebug
        let nodeId = entry.id
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
        return nodeId
    }

    func agentDidCreateToolNode(name: String) -> UUID {
        var entry = ChatEntry(kind: .toolCall, text: "", toolName: name)
        entry.origin = .system
        entry.stream = .activity
        let nodeId = entry.id
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
        return nodeId
    }

    // MARK: - Streaming deltas

    func agentDidReceiveTextDelta(_ delta: String, nodeId: UUID) {
        enqueueStreamingDelta(delta, nodeId: nodeId)
    }

    func agentDidReceiveThinkingDelta(_ delta: String, nodeId: UUID) {
        enqueueStreamingDelta(delta, nodeId: nodeId)
    }

    // MARK: - Tool calls

    func agentDidStartToolCall(id: String, name: String, nodeId: UUID) {
        enqueueUpdate { [weak self] in
            self?.flushPendingStreamingUpdates()
            self?.tree.updateEntry(id: nodeId) { entry in
                entry.toolName = name
            }
        }
    }

    func agentDidCompleteToolInput(id: String, name: String, input: [String: Any], nodeId: UUID) {
        let path = (input["path"] as? String)
            ?? (input["file_path"] as? String)
            ?? (input["directory"] as? String)
            ?? ""
        let summary = path.isEmpty ? name : (path as NSString).lastPathComponent
        let json: String?
        do {
            let data = try JSONSerialization.data(withJSONObject: input)
            json = String(data: data, encoding: .utf8)
        } catch {
            logger.error("Failed to encode tool input for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            json = nil
        }
        enqueueUpdate { [weak self] in
            self?.flushPendingStreamingUpdates()
            self?.tree.updateEntry(id: nodeId) { entry in
                entry.toolName = name
                entry.toolInput = summary
                entry.toolInputJson = json
            }
        }
    }

    func agentDidFinishToolCall(id: String, name: String, result: String, isError: Bool, nodeId: UUID) {
        enqueueUpdate { [weak self] in
            self?.flushPendingStreamingUpdates()
            self?.tree.updateEntry(id: nodeId) { entry in
                entry.toolResult = result
                entry.isToolError = isError
            }
            self?.appendSettledLogEntry(nodeId)
        }
    }

    // MARK: - Progress and lifecycle

    func agentDidUpdateProgress(_ progress: AgentProgress) {
        enqueueUpdate { [weak self] in
            self?.manager?.agentProgress = progress
        }
    }

    /// Warnings that arrive as prose rather than as a typed event: a
    /// persistence failure, an MCP authorization prompt, and any agent-event
    /// banner the typed handler below declined.
    ///
    /// Mid-turn feedback is deliberately absent from that list.
    /// `agentDidReceiveHarnAgentEvent` sees those first and classifies them
    /// from `feedbackKind`, so this method used to hold a second classifier
    /// that recovered the same token by string-searching the rendered banner —
    /// a parser for a sentence Burin had just finished writing.
    func agentDidReceiveWarning(_ message: String) {
        if let reliability = RuntimeFeedbackAdvisoryKind.classifyReliability(banner: message) {
            surfaceReliabilityAdvisory(reliability, rawMessage: message)
            return
        }
        surfaceGenericWarning(message)
    }

    func agentReviewChangesetUpdated(_ changeset: HarnReviewChangeset) {
        enqueueUpdate {
            PendingEditsManager.shared.reviewChangeset = changeset
        }
    }

    /// Append a typed runtime-feedback advisory bubble.
    ///
    /// The body arrives as `event.message` — the guidance the runtime wrote,
    /// with no routing label to strip. The advisory's own title comes from the
    /// typed kind.
    private func surfaceRuntimeFeedbackAdvisory(
        _ advisory: RuntimeFeedbackAdvisoryKind,
        body: String
    ) {
        var entry = ChatEntry(kind: .assistantText, text: body)
        entry.origin = .system
        entry.stream = .activity
        entry.advisoryKind = advisory
        enqueueUpdate { [weak self] in
            guard let self else { return }
            self.tree.append(entry: entry, parentId: nil)
        }
    }

    /// Append a typed reliability advisory bubble. The banner shape is
    /// "<Title>[: <message>]" (e.g. "Agent loop appears stuck: …"); we strip the
    /// leading title segment so the body shows the runtime's detail, and the
    /// advisory view renders the title as its label.
    private func surfaceReliabilityAdvisory(
        _ advisory: RuntimeFeedbackAdvisoryKind,
        rawMessage: String
    ) {
        let segments = rawMessage.components(separatedBy: ": ")
        let body: String
        if segments.count >= 2 {
            body = segments[1...].joined(separator: ": ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            body = ""
        }
        surfaceReliabilityAdvisory(advisory, body: body)
    }

    private func surfaceReliabilityAdvisory(
        _ advisory: RuntimeFeedbackAdvisoryKind,
        body: String
    ) {
        var entry = ChatEntry(kind: .assistantText, text: body)
        entry.origin = .system
        entry.stream = .activity
        entry.advisoryKind = advisory
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    /// The arm nothing classified.
    ///
    /// It used to prefix `"Warning: "` onto whatever arrived, so an
    /// unrecognized banner reached the transcript as
    /// "Warning: Judge nudged: some_new_kind: …" — a routing label, a wire
    /// token, and the guidance, in that order. #6683 stopped the re-prefixing
    /// and stripped the routing label back off; this change removes the label
    /// at its source, so there is nothing left to strip and the message is
    /// appended as written.
    ///
    /// The row already reads as Burin's own note through `origin` and its
    /// leading icon, so the word "Warning" was carrying nothing the
    /// presentation did not.
    private func surfaceGenericWarning(_ message: String) {
        var entry = ChatEntry(kind: .assistantText, text: message)
        entry.origin = .system
        entry.stream = .activity
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    /// A pipeline log line at warn or error level. It joins the transcript as a
    /// system notice carrying its diagnostic code, so the density filter can
    /// classify it by type; whether it is on screen is the transcript's call,
    /// not this method's.
    func agentDidReceiveNotice(_ notice: TranscriptNotice) {
        var entry = ChatEntry(kind: .assistantText, text: notice.text)
        entry.origin = .system
        entry.stream = notice.staysInConversation ? .conversation : .activity
        entry.notice = notice
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    func agentMCPAuthorizationRedirectURI() -> String? {
        MCPConnectionService.localRedirectURI
    }

    func agentDidReceiveMCPAuthorizationLink(_ authorization: HarnMCPAuthorizationLink) {
        enqueueUpdate { [weak self] in
            let opened = URL(string: authorization.authorizeURL)
                .map { NSWorkspace.shared.open($0) } ?? false
            let server = authorization.serverNameForDisplay
            let prefix = opened
                ? "MCP authorization required for \(server). I opened the browser."
                : "MCP authorization required for \(server)."
            let destination = authorization.authorizeURL.markdownLinkDestination
            var entry = ChatEntry(
                kind: .assistantText,
                text: "\(prefix)\n\n[Authorize \(server)](<\(destination)>)",
                stream: .conversation
            )
            entry.origin = .system
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    func agentDidCompleteMCPAuthorization(_ completion: HarnMCPOAuthCallbackCompletion) {
        enqueueUpdate { [weak self] in
            var entry = ChatEntry(
                kind: .assistantText,
                text: "MCP authorization completed for \(completion.serverNameForDisplay).",
                stream: .conversation
            )
            entry.origin = .system
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    func agentDidEmitReminder(_ reminder: ReminderEntry) {
        enqueueUpdate { [weak self] in
            self?.manager?.markPendingReminderDelivered(reminder)
        }
    }

    func agentDidEmitArtifact(_ artifact: ArtifactEntry) {
        let label = ArtifactRowLabel.label(for: artifact)
        var entry = ChatEntry(kind: .artifact, text: label, artifact: artifact)
        entry.origin = .transcript
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    func agentDidReceiveHandoff(_ event: HandoffEventEntry) {
        enqueueUpdate { [weak self] in
            guard let projectRoot = self?.manager?.projectRoot, !projectRoot.isEmpty else { return }
            NotificationCenter.default.post(
                name: .personaHandoffArrived,
                object: nil,
                userInfo: [
                    PersonaHandoffNotificationUserInfoKey.projectRoot: projectRoot,
                    PersonaHandoffNotificationUserInfoKey.event: event
                ]
            )
        }
    }

    func agentDidDeliverInjectedUserMessage(messageId: String, content: String?) {
        enqueueUpdate { [weak self] in
            guard let self else { return }
            // Hot path: reconcile the local optimistic bubble first.
            if self.manager?.reconcileDeliveredUserMessage(
                messageId: messageId,
                content: content
            ) == true {
                return
            }
            // Crash-recovery / cross-surface path: no local bubble was
            // appended at inject time, but Harn delivered a user message
            // anyway. Append it now so the transcript stays complete.
            // We only do this when Harn included the rendered content —
            // otherwise we'd have a phantom bubble with no text.
            guard let content, !content.isEmpty else { return }
            var entry = ChatEntry(kind: .userMessage, text: content)
            entry.origin = .transcript
            entry.stream = .conversation
            entry.injectMessageId = messageId
            entry.injectState = .delivered
            self.tree.append(entry: entry, parentId: nil)
        }
    }

    func noteFinish(_ end: HarnNaturalTurnEnd) {
        let notice: ChatEntry? = switch end {
        case .unchecked: .uncheckedFinishNotice()
        case .unverified(let text): .turnOutcomeNotice(text, level: .warn, remedies: [.otherModel], model: model)
        case .completed, .notFinished: nil
        }
        state.withLock { $0.finishNotice = notice }
    }

    func agentDidComplete(summary: String?) {
        let notice = state.withLock { state -> ChatEntry? in
            defer { state.finishNotice = nil }
            return state.finishNotice
        }
        enqueueUpdate { [weak self] in
            self?.releaseCardApprovalsAtTurnEnd()
            self?.flushPendingStreamingUpdates()
            self?.tree.finishStreamingEntries()
            if let notice { self?.tree.append(entry: notice, parentId: nil) }
            self?.appendSettledTurnToLog()
            self?.manager?.isProcessing = false
            self?.manager?.agentProgress = nil
            NotificationManager.shared.playAgentFinishSoundIfEnabled(outcome: .completed)
        }
        // Kick off the end-of-turn sitrep on a background task so the UI
        // unblocks immediately. The sitrep itself runs a small Harn
        // pipeline against `agent/sitrep` (Harn v0.8.42+) which calls
        // `std/agent/sitrep::agent_sitrep` with the current transcript.
        // We don't await the result — the @Published `sitrepCard` flips
        // when the pipeline returns, and the view re-renders.
        guard SitrepSettings.enabled() else {
            return
        }
        Task { [weak self] in
            await self?.requestEndOfTurnSitrep()
        }
    }

    /// Run the `agent/sitrep` pipeline against the just-finished
    /// transcript and stash the result on `manager.sitrepCard` for the
    /// view to render. Best-effort: errors are logged and the card is
    /// left nil so the UI just doesn't show anything (rather than
    /// surfacing a noisy failure under a completed turn).
    private func requestEndOfTurnSitrep() async {
        guard let manager else { return }
        let audience = SitrepSettings.audience()
        let maxTokens = SitrepSettings.maxTokens(for: audience)
        guard let card = await SitrepPipelineRunner.shared.run(
            manager: manager,
            audience: audience,
            maxTokens: maxTokens
        ) else {
            return
        }
        await MainActor.run { [weak self] in
            guard self?.ownsTurn == true else { return }
            self?.manager?.sitrepCard = card
        }
    }

    func agentDidFail(error: String) {
        agentDidFail(HarnTurnFailure(message: error))
    }

    func agentDidFail(_ failure: HarnTurnFailure) {
        let entry = ChatEntry.turnOutcomeNotice(
            "Error: \(failure.message)", level: .error, remedies: failure.remedies, model: model
        )
        enqueueUpdate { [weak self] in
            self?.releaseCardApprovalsAtTurnEnd()
            self?.flushPendingStreamingUpdates()
            self?.tree.finishStreamingEntries()
            self?.manager?.isProcessing = false
            self?.manager?.agentProgress = nil
            self?.tree.append(entry: entry, parentId: nil)
            self?.appendSettledTurnToLog()
            NotificationManager.shared.playAgentFinishSoundIfEnabled(outcome: .failed)
        }
    }

    func agentDidCancel() {
        // A stop adds no transcript line; the idle composer is the signal.
        // The readable log still records that the run stopped.
        let logNotice = ChatEntry.turnOutcomeNotice("Agent run cancelled.", level: .info)
        enqueueUpdate { [weak self] in
            self?.releaseCardApprovalsAtTurnEnd()
            self?.flushPendingStreamingUpdates()
            self?.tree.finishStreamingEntries()
            self?.manager?.isProcessing = false
            self?.manager?.agentProgress = nil
            self?.appendSettledTurnToLog()
            self?.appendLogEntry(logNotice)
            NotificationManager.shared.playAgentFinishSoundIfEnabled(outcome: .cancelled)
        }
    }

    // MARK: - Debug trace

    func agentDidPerformBuiltinCall(name: String, args: String, result: String, durationSeconds: Double) {
    }

    func agentDidPerformHostCall(name: String, args: String, result: String, durationSeconds: Double) {
    }

    // MARK: - User questions

    @MainActor
    func agentDidAskQuestion(_ question: AgentQuestionRequest) async -> String? {
        guard ownsTurn, let manager else { return nil }
        return await manager.requestPlannerQuestion(question)
    }

    @MainActor
    func agentCanAskQuestion() async -> Bool { ownsTurn && manager != nil }

    // MARK: - Tool approval

    @MainActor
    func agentShouldExecuteTool(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        guard ownsTurn else { return AgentToolApprovalDecision(approved: false) }
        guard let manager else {
            return AgentToolApprovalDecision(approved: true)
        }
        return await manager.approvalQueue.request(request)
    }

    @MainActor
    func agentShowsCard(for request: PermissionApprovalRequest) async -> Bool {
        guard ownsTurn, let manager else { return false }
        return await manager.approvalQueue.sessionCachedAction(for: request) == nil
    }

    @MainActor
    func agentConsumeCardApproval(tool: String, command: String) async -> Bool {
        guard ownsTurn, let manager else { return false }
        return await manager.approvalQueue.consumeCardApproval(tool: tool, command: command)
    }

    @MainActor
    func agentReleaseCardApproval(toolCallId: String) async {
        guard ownsTurn, let manager else { return }
        await manager.approvalQueue.releaseCardApproval(toolCallId: toolCallId)
    }

    @MainActor
    private func releaseCardApprovalsAtTurnEnd() {
        guard ownsTurn, let queue = manager?.approvalQueue else { return }
        Task { await queue.releaseAllCardApprovals() }
    }

    @MainActor
    func agentShouldTrustWorkspace(for request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        guard ownsTurn, let manager else {
            return AgentToolApprovalDecision(approved: false, reason: PermissionPolicyStore.untrustedFolderRefusal)
        }
        return await manager.answerWorkspaceTrustAsk(request)
    }

    // MARK: - Plan mode (#411 — emit_plan)

    nonisolated func agentDidEmitPlan(plan: [String: Any], rawText: String) async -> Bool {
        guard manager != nil else { return false }
        // `plan` is non-Sendable `[String: Any]`; serialize it to `Data`
        // (Sendable) to cross onto the main actor, where it is restored and
        // handed to the @MainActor recorder. Emit-plan is JSON-origin and
        // rare, so the round-trip is immaterial.
        let planData = try? JSONSerialization.data(withJSONObject: plan)
        return await recordEmittedPlanOnMain(planData: planData, rawText: rawText)
    }

    @MainActor
    private func recordEmittedPlanOnMain(planData: Data?, rawText: String) -> Bool {
        guard ownsTurn, let manager else { return false }
        let plan = planData
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            ?? [:]
        manager.recordEmittedPlan(plan: plan, rawText: rawText)
        manager.requestNotebookMilestone()
        return true
    }

    // MARK: - Exploration

    func agentDidStartExploration(_ query: String, kind: String) {
        var entry = ChatEntry(kind: .explorationResult, text: "Exploring: \(query)", isStreaming: true)
        entry.origin = .system
        entry.stream = .activity
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    func agentDidFinishExploration(_ query: String, snippetCount: Int) {
        var entry = ChatEntry(kind: .explorationResult, text: "Found \(snippetCount) results for: \(query)")
        entry.origin = .system
        entry.stream = .activity
        enqueueUpdate { [weak self] in
            self?.tree.append(entry: entry, parentId: nil)
        }
    }

    // MARK: - Call lifecycle

    func agentDidStartCall(
        callId: String, callType: String, name: String, script: String?, metadata: [String: Any]
    ) {
        pipelineBridge?.recordCallStart(
            callId: callId, callType: callType, name: name, script: script, metadata: metadata
        )
    }

    func agentDidMeasureInferenceSpeed(_ speed: HarnACPInferenceSpeedUpdateMetaHarn) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager, speed.isFinal || manager.isProcessing else { return }
            let previous = manager.runtimeState.inferenceSpeed
            manager.runtimeState.inferenceSpeed = speed
            let newCall = previous?.callId != speed.callId || previous?.isFinal == true
            guard !speed.isFinal, speed.replayed != true, speed.phase == "responding",
                  speed.outputTokens > 0, newCall || speed.outputTokens > (previous?.outputTokens ?? 0),
                  var progress = manager.agentProgress else { return }
            progress.lastActivityAt = Date()
            if progress.description == HarnHostServer.turnRunningDescription {
                progress.description = "Writing an answer..."
            }
            manager.agentProgress = progress
        }
    }

    // swiftlint:disable:next function_parameter_count
    func agentDidEndCall(
        callId: String, callType: String, name: String, script: String?,
        durationMs: Int, status: String, metadata: [String: Any]
    ) {
        pipelineBridge?.recordCallEnd(
            callId: callId, callType: callType, name: name, script: script,
            durationMs: durationMs, status: status, metadata: metadata
        )
    }

}

extension IDEAgentDelegate {
    // MARK: - Skills & Tool Vault

    func agentSkillActivated(name: String, iteration: Int, reason: String?) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            // Replace any prior snapshot of this skill so iteration /
            // reason stay fresh; preserve `allowedTools` if we've
            // already seen a `skill_scope_tools` event for it.
            let existing = manager.runtimeState.activeSkills.first(where: { $0.name == name })
            let skill = ActiveSkill(
                name: name,
                iteration: iteration,
                reason: reason,
                allowedTools: existing?.allowedTools ?? []
            )
            var skills = manager.runtimeState.activeSkills
            skills.removeAll { $0.name == name }
            skills.append(skill)
            manager.runtimeState.activeSkills = skills
            manager.runtimeState.skillStates = mergeLoadedSkillState(
                manager.runtimeState.skillStates,
                name: name,
                iteration: iteration,
                reason: reason,
                allowedTools: skill.allowedTools
            )
        }
    }

    func agentSkillDeactivated(name: String, iteration: Int) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            manager.runtimeState.activeSkills.removeAll { $0.name == name }
        }
    }

    func agentSkillScopeTools(skillName: String, allowedTools: [String]) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            var skills = manager.runtimeState.activeSkills
            if let idx = skills.firstIndex(where: { $0.name == skillName }) {
                skills[idx] = skills[idx].withAllowedTools(allowedTools)
            } else {
                // A scope event before activation is unusual but
                // harmless — record it so the chip row can still show
                // the narrowed vocabulary.
                skills.append(ActiveSkill(
                    name: skillName,
                    iteration: 0,
                    reason: nil,
                    allowedTools: allowedTools
                ))
            }
            manager.runtimeState.activeSkills = skills
            manager.runtimeState.skillStates = mergeLoadedSkillState(
                manager.runtimeState.skillStates,
                name: skillName,
                iteration: nil,
                reason: nil,
                allowedTools: allowedTools
            )
        }
    }

    func agentSkillStatesUpdated(_ states: [SkillStateSnapshot]) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            manager.runtimeState.skillStates = mergeSkillStates(
                manager.runtimeState.skillStates,
                states
            )
        }
    }

    func agentToolSearchQuery(query: String, strategy: String?, mode: String?) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            manager.runtimeState.lastToolSearch = ToolSearchSnapshot(
                query: query,
                promoted: [],
                strategy: strategy,
                mode: mode
            )
        }
    }

    func agentToolSearchResult(promoted: [String], strategy: String?, mode: String?) {
        enqueueUpdate { [weak self] in
            guard let manager = self?.manager else { return }
            let priorQuery = manager.runtimeState.lastToolSearch?.query ?? ""
            manager.runtimeState.lastToolSearch = ToolSearchSnapshot(
                query: priorQuery,
                promoted: promoted,
                strategy: strategy,
                mode: mode
            )
        }
    }
}

extension IDEAgentDelegate {
    func agentDidBindHistoryAnchor(_ anchor: HarnHistoryAnchor, nodeId: UUID) {
        enqueueUpdate { [weak self] in
            self?.tree.updateEntry(id: nodeId) { $0.historyAnchor = anchor }
        }
    }

    func agentDidBindUserHistoryAnchor(_ anchor: HarnHistoryAnchor, messageId: String) {
        enqueueUpdate { [weak self] in
            guard let self, let node = self.tree.nodes.first(where: {
                $0.value.entry.id.uuidString == messageId || $0.value.entry.injectMessageId == messageId
            }) else { return }
            // The wire message id is also the turn's file checkpoint id.
            self.tree.updateEntry(id: node.key) {
                $0.historyAnchor = anchor
                $0.isUnsent = false
                $0.callerMessageId = $0.callerMessageId ?? messageId
            }
            self.manager?.representedSessionID = anchor.sessionId
            self.manager?.completeCanonicalAcceptance(messageID: node.value.entry.id, accepted: true)
            if let context = self.historyContext {
                do {
                    try context.history.bindCanonicalSession(anchor.sessionId, to: context)
                } catch {
                    self.logger.error("Could not adopt the acknowledged canonical session: \(error.localizedDescription)")
                    return
                }
            }
        }
    }

    func agentDidFinishTextNode(_ nodeId: UUID) {
        enqueueUpdate { [weak self] in
            self?.flushPendingStreamingUpdates()
            self?.tree.updateEntry(id: nodeId) { entry in
                entry.isStreaming = false
            }
            self?.appendSettledLogEntry(nodeId)
        }
    }

    @MainActor private func appendSettledLogEntry(_ nodeId: UUID) {
        guard let entry = tree.nodes[nodeId]?.entry else { return }
        appendLogEntry(entry)
    }

    @MainActor private func appendLogEntry(_ entry: ChatEntry) {
        guard !initialLogEntryIDs.contains(entry.id),
              let context = conversationLogContext,
              !entry.isStreaming,
              entry.stream != .internalDebug,
              entry.kind == .assistantText || entry.kind == .toolCall else { return }
        conversationLogService.appendEntry(entry, to: context)
    }

    @MainActor func preserveStoppedTurnInLog() {
        guard ownsTurn else { return }
        flushPendingStreamingUpdates()
        // Stop invalidates queued callbacks before they can settle these rows.
        // Freeze the visible turn into its original log without accepting late UI updates.
        for node in tree.activePath() {
            var entry = node.entry
            entry.isStreaming = false
            appendLogEntry(entry)
        }
    }

    @MainActor private func appendSettledTurnToLog() {
        for node in tree.activePath() {
            appendSettledLogEntry(node.id)
        }
    }

    func agentDidReceiveHarnAgentEvent(_ event: HarnAgentEventParams) -> Bool {
        if let guidance = event.guidanceResolution {
            if guidanceNoticeTracker.claim() {
                let noun = guidance.loaded == 1 ? "file" : "files"
                let counts = "Workspace guidance: \(guidance.loaded) \(noun) loaded, \(guidance.omitted) omitted."
                let summary = ([counts] + guidance.files.compactMap(\.protectionNotice)).joined(separator: "\n")
                let files = guidance.files.map { file in
                    let status = !file.delivered ? "omitted" : file.truncated ? "partly loaded" : "loaded"
                    return "- \(file.path) (\(file.scope), \(status))"
                }.joined(separator: "\n")
                var entry = ChatEntry(kind: .assistantText, text: "\(summary)\n\n## Guidance files\n\(files)")
                entry.origin = .system
                entry.stream = .activity
        enqueueUpdate { [weak self] in
                    self?.tree.append(entry: entry, parentId: nil)
                }
            }
            return true
        }
        guard let advisory = RuntimeFeedbackAdvisoryKind.classify(event: event) else {
            return false
        }
        let body = event.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if advisory.isReliabilityPrimitive {
            surfaceReliabilityAdvisory(advisory, body: body)
        } else {
            surfaceRuntimeFeedbackAdvisory(advisory, body: body)
        }
        return true
    }

    /// The UI smoke's synthetic load belongs at the presentation boundary it
    /// measures. The prior insertion point was the end-of-turn fallback, which
    /// is skipped whenever Harn has already streamed any assistant text. That
    /// made a healthy one-chunk reply bypass the 4,000-chunk load generator and
    /// left the smoke waiting on counters that could never advance.
    private func injectAutomationStreamingBurstIfNeeded(nodeId: UUID) {
        guard automationStreamingBurstCount > 0 else { return }
        let shouldInject = state.withLock { state in
            guard !state.injectedAutomationStreamingBurst else { return false }
            state.injectedAutomationStreamingBurst = true
            return true
        }
        guard shouldInject else { return }
        for _ in 0..<automationStreamingBurstCount {
            enqueueStreamingDelta("x", nodeId: nodeId)
        }
    }

    /// Provider transports can deliver thousands of tiny chunks in one burst.
    /// Buffer off-main and publish at a human-visible cadence so the root editor
    /// view does not recompute all of its chrome once per transport fragment.
    private func enqueueStreamingDelta(_ delta: String, nodeId: UUID) {
        guard !delta.isEmpty else { return }
        guard streamingBuffer.enqueue(delta, nodeID: nodeId) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.streamingFlushInterval) { [weak self] in
            self?.flushPendingStreamingUpdates()
        }
    }

    @MainActor
    private func flushPendingStreamingUpdates() {
        guard ownsTurn else {
            _ = streamingBuffer.drain { _ in true }
            return
        }
        let batch = streamingBuffer.drain { tree.nodes[$0] != nil }
        guard batch.chunkCount > 0 else { return }
        for nodeId in batch.nodeOrder {
            guard let chunks = batch.deltas[nodeId] else { continue }
            tree.appendText(chunks.joined(), to: nodeId)
        }
        StreamingPresentationDiagnostics.recordFlush(chunkCount: batch.chunkCount)
        logger.debug("Published streaming batch containing \(batch.chunkCount, privacy: .public) provider chunks across \(batch.nodeOrder.count, privacy: .public) transcript nodes")
    }

    @MainActor
    func flushPendingStreamingUpdatesForTests() {
        flushPendingStreamingUpdates()
    }
}

private func mergeSkillStates(
    _ existing: [SkillStateSnapshot],
    _ incoming: [SkillStateSnapshot]
) -> [SkillStateSnapshot] {
    incoming.reduce(existing) { states, state in
        mergeSkillState(states, state)
    }
}

private func mergeSkillState(
    _ existing: [SkillStateSnapshot],
    _ incoming: SkillStateSnapshot
) -> [SkillStateSnapshot] {
    var states = existing
    guard let index = states.firstIndex(where: { $0.name == incoming.name }) else {
        states.append(incoming)
        return states.sorted { $0.name < $1.name }
    }
    let current = states[index]
    states[index] = SkillStateSnapshot(
        name: current.name,
        state: mergedState(current: current, incoming: incoming),
        eligible: current.eligible || incoming.eligible,
        shown: current.shown || incoming.shown,
        omitted: current.omitted || incoming.omitted,
        loaded: current.loaded || incoming.loaded,
        reason: current.reason ?? incoming.reason,
        omissionReason: current.omissionReason ?? incoming.omissionReason,
        allowedTools: incoming.allowedTools.isEmpty ? current.allowedTools : incoming.allowedTools,
        iteration: incoming.iteration ?? current.iteration
    )
    return states.sorted { $0.name < $1.name }
}

private func mergeLoadedSkillState(
    _ existing: [SkillStateSnapshot],
    name: String,
    iteration: Int?,
    reason: String?,
    allowedTools: [String]
) -> [SkillStateSnapshot] {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return existing }
    let loaded = SkillStateSnapshot(
        name: name,
        state: .loaded,
        eligible: true,
        shown: false,
        omitted: false,
        loaded: true,
        reason: reason,
        allowedTools: allowedTools,
        iteration: iteration
    )
    return mergeSkillState(existing, loaded)
}

private func mergedState(
    current: SkillStateSnapshot,
    incoming: SkillStateSnapshot
) -> SkillActivationState {
    if current.loaded || incoming.loaded { return .loaded }
    if current.shown || incoming.shown { return .shown }
    if current.omitted || incoming.omitted { return .omitted }
    return .eligible
}

private extension String {
    var markdownLinkDestination: String {
        replacingOccurrences(of: ">", with: "%3E")
    }
}
