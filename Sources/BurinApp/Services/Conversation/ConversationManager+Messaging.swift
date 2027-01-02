//
//  ConversationManager+Messaging.swift
//  burin
//
//  Message sending, routing, retry, and rollback logic.
//

import Foundation
import os
import BurinCore

private let conversationMessagingLogger = Logger(subsystem: "com.burin.code", category: "Conversation")

extension ConversationManager {
    var canSubmitComposerMessage: Bool {
        guard !admittingTurn, !isBeingDeleted else { return false }
        // The draft stays in the field until such a question is answered.
        if let question = pendingPlannerQuestion?.request, !question.yesOptions.isEmpty { return false }
        return !isProcessing || canSteerActiveRun
    }

    func preparePersonaRun(_ manifest: PersonaManifest, fixtureName: String? = nil) {
        chatMode = .agent
        pendingPersonaInvocation = PersonaInvocationBuilder.invocation(
            for: manifest,
            fixtureName: fixtureName,
            githubToken: SecretsManager.shared.githubToken
        )
    }

    func invokePersona(_ manifest: PersonaManifest, fixtureName: String? = nil) {
        preparePersonaRun(manifest, fixtureName: fixtureName)
        let prompt = pendingPersonaInvocation?.launchPrompt ?? "Run \(manifest.name)."
        sendMessage(prompt)
    }

    /// `literal` sends the text as the person's words: a leading slash is not
    /// a command, as when a plan change request begins with one.
    /// `displayText` is the short action label the bubble shows when the host,
    /// not the person, composed `text`; the model still receives `text`.
    /// `typed` is what the message box held, which gets it back if the message
    /// joins a running reply that ends before the agent reads it.
    func sendMessage(_ text: String, literal: Bool = false, displayText: String? = nil, typed: TypedMessage? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // One-shot debug-launch interceptor (set by DebugTaskPromptSheet
        // when the user chose "Use chat input"). We surface the message
        // in the tree for continuity, then hand off to the debug launcher
        // and clear the hook so subsequent chats run normally.
        if let launcher = pendingChatDebugLaunch, !trimmed.isEmpty {
            pendingChatDebugLaunch = nil
            var entry = ChatEntry(kind: .userMessage, text: trimmed)
            entry.origin = .ideUser
            entry.stream = .conversation
            entry.displayText = displayText
            tree.append(entry: entry, parentId: nil)
            launcher(trimmed)
            return
        }

        guard provider != nil, !isBeingDeleted else { return }

        // Warm the on-device title model during this turn so it is resident when
        // the turn finalizes and a title is generated. Idempotent and a no-op
        // when Apple Intelligence is unavailable.
        if !trimmed.isEmpty, SessionTitleSettings.load().usesOnDeviceModel {
            OnDeviceTextService.shared.prewarm()
        }

        if !literal {
            if handleBuiltInSlashCommand(trimmed) { return }

            // Handle custom slash commands
            if handleCustomSlashCommand(trimmed, typed: typed) { return }
        }

        if let pending = pendingPlannerQuestion {
            submitPlannerAnswer(entryID: pending.id, answer: trimmed)
            return
        }

        // Typing while the agent is running is steering input, not stop: a
        // `session/prompt` steer joins the turn at its next safe point, as in
        // the TUI. Hard-cancel stays on the explicit Cancel button.
        if isProcessing, runtimeState.activeExecutionState == .local {
            sendMidTurnSteering(trimmed, displayText: displayText, typed: typed)
            return
        }

        if isProcessing, runtimeState.activeExecutionState == .localStarting {
            return
        }

        // A send whose prompt hooks are still running owns the staged images
        // and attachments until it is admitted; a second send would race it.
        if isProcessing || admittingTurn {
            return
        }

        pendingDisplayText = displayText
        executeMessage(text)
    }

    /// Send a message typed while a turn runs. `.afterStep` joins the running
    /// turn at its next safe point; `.now` also ends that turn so the message
    /// opens the next one at once. The bubble's id is the message's id on the
    /// wire, so Harn's `user_message` update reconciles this same bubble.
    func sendMidTurnSteering(
        _ text: String,
        delivery: MidTurnDelivery = .afterStep,
        entryID: UUID = UUID(),
        content: UserTurnContent? = nil,
        objective: String? = nil,
        displayText: String? = nil,
        typed: TypedMessage? = nil
    ) {
        var userEntry = ChatEntry(id: entryID, kind: .userMessage, text: text)
        userEntry.origin = .ideUser
        userEntry.stream = .conversation
        userEntry.displayText = displayText
        userEntry.injectMessageId = entryID.uuidString
        userEntry.injectState = .pending
        userEntry.userTurnContent = content
        tree.append(entry: userEntry, parentId: nil)
        appendConversationLogEntry(userEntry)

        guard let bridge = activeVMBridge,
              bridge.isRunning,
              bridge.promptDeliveryCapability.supportsSteer
        else {
            updateInjectState(entryId: entryID, state: .failed)
            appendMidTurnSteeringNotice(delivered: false)
            completeCanonicalAcceptance(messageID: entryID, accepted: false)
            return
        }
        activeExecutionRequestIDs.insert(entryID)
        appendMidTurnSteeringNotice(delivered: true)
        deliverSteering(
            entryId: entryID,
            payload: content.map { .blocks($0.blocks) } ?? .text(text),
            objective: objective,
            interrupt: delivery == .now,
            typed: typed,
            bridge: bridge
        )
    }

    /// One delivery attempt for a pending bubble. Its outcome is the single
    /// place the bubble's lifecycle settles, including a replacement re-send.
    private func deliverSteering(
        entryId: UUID,
        payload: SteeringPayload,
        objective: String?,
        interrupt: Bool,
        typed: TypedMessage?,
        bridge: HarnVMBridge
    ) {
        let ownerGeneration = executionGeneration
        let messageId = entryId.uuidString
        Task { [weak self] in
            let outcome: PromptDeliveryOutcome
            do {
                switch payload {
                case .blocks(let blocks):
                    outcome = try await bridge.deliverUserMessage(
                        content: .array(blocks), messageId: messageId,
                        objective: objective, interruptRunningTurn: interrupt
                    )
                case .text(let text):
                    outcome = try await bridge.deliverUserMessage(
                        text, messageId: messageId,
                        objective: objective, interruptRunningTurn: interrupt
                    )
                }
            } catch {
                outcome = .unavailable
            }
            await MainActor.run {
                guard let self else { return }
                let stopped = self.executionGeneration != ownerGeneration
                self.settleSteering(entryId: entryId, typed: typed, outcome: outcome, stopped: stopped, bridge: bridge)
            }
        }
    }

    private func settleSteering(
        entryId: UUID, typed: TypedMessage?, outcome: PromptDeliveryOutcome, stopped: Bool, bridge: HarnVMBridge
    ) {
        let state = tree.nodes[entryId]?.entry.injectState
        let replacement = runtimeState.pendingSteeringReplacements.removeValue(forKey: entryId)
        let replacementDraft = replacement.map { TypedMessage(text: $0) }
        var unread: TypedMessage?
        switch outcome {
        case .inserted:
            updateInjectState(entryId: entryId, state: .delivered)
            // The agent has the first wording and never gets the new one.
            if stopped { unread = replacementDraft }
        case .withdrawn where !stopped && state == .replacing:
            if let replacement {
                let replacementContent = tree.nodes[entryId]?.entry.userTurnContent?
                    .replacingPrompt(replacement)
                tree.updateEntry(id: entryId) { entry in
                    entry.text = replacement
                    entry.userTurnContent = replacementContent
                    entry.injectState = .pending
                }
                let payload = replacementContent.map { SteeringPayload.blocks($0.blocks) }
                    ?? .text(replacement)
                deliverSteering(entryId: entryId, payload: payload, objective: nil,
                                interrupt: false, typed: replacementDraft, bridge: bridge)
            }
            return
        case .unavailable where !stopped:
            updateInjectState(entryId: entryId, state: .failed)
            completeCanonicalAcceptance(messageID: entryId, accepted: false)
        case .withdrawn, .unavailable:
            completeCanonicalAcceptance(messageID: entryId, accepted: false)
            // The person withdrew it, or another chat is shown now.
            if state != nil, state != .revoking { unread = replacementDraft ?? typed }
            if state == .revoking || unread != nil {
                removeUnreadMessage(entryId)
            } else {
                updateInjectState(entryId: entryId, state: .failed)
            }
        }
        handBack(unread, entryId: entryId)
    }

    /// Takes a message the agent never read out of the chat, with the line that
    /// says it was sent.
    private func removeUnreadMessage(_ entryId: UUID) {
        let notice = tree.nodes[entryId]?.children.first { tree.nodes[$0]?.entry.text == Self.steeringSentNotice }
        if let notice { tree.remove(id: notice) }
        tree.remove(id: entryId)
    }

    /// Returns what the person typed to the message box. The messages of one
    /// stop return together, so they keep their order however Harn answers.
    private func handBack(_ message: TypedMessage?, entryId: UUID) {
        guard let index = runtimeState.stoppedMessages.firstIndex(where: { $0.entryId == entryId }) else {
            if let message { returnedMessages.append(message) }
            return
        }
        runtimeState.stoppedMessages[index].typed = message
        runtimeState.stoppedMessages[index].isSettled = true
        guard runtimeState.stoppedMessages.allSatisfy(\.isSettled) else { return }
        returnedMessages += runtimeState.stoppedMessages.compactMap(\.typed)
        runtimeState.stoppedMessages = []
    }

    /// Update a pending bubble's delivery state. No-op when the entry can no
    /// longer be found (e.g. the tree was truncated by walk-back).
    func updateInjectState(entryId: UUID, state: ChatEntryInjectState) {
        tree.updateEntry(id: entryId) { $0.injectState = state }
    }

    /// Change a message Harn has not inserted yet: withdraw it, then send the
    /// new text under the same id once the withdrawal lands. If Harn inserted
    /// it first, the bubble settles as delivered with its original text.
    func replacePendingUserMessage(entryId: UUID, content: String) {
        let replacement = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty, let bridge = pendingSteeringBridge(for: entryId) else { return }
        runtimeState.pendingSteeringReplacements[entryId] = replacement
        updateInjectState(entryId: entryId, state: .replacing)
        if !bridge.withdrawPendingPrompt(messageId: entryId.uuidString) {
            runtimeState.pendingSteeringReplacements.removeValue(forKey: entryId)
            updateInjectState(entryId: entryId, state: .pending)
        }
    }

    /// Withdraw a message Harn has not inserted yet.
    func withdrawPendingUserMessage(entryId: UUID) {
        guard let bridge = pendingSteeringBridge(for: entryId) else { return }
        updateInjectState(entryId: entryId, state: .revoking)
        if !bridge.withdrawPendingPrompt(messageId: entryId.uuidString) {
            updateInjectState(entryId: entryId, state: .pending)
        }
    }

    /// The bridge that owns a pending bubble's request. A pending bubble with
    /// no bridge left can never land, so it settles as failed.
    private func pendingSteeringBridge(for entryId: UUID) -> HarnVMBridge? {
        guard let node = tree.nodes[entryId],
              node.entry.kind == .userMessage,
              node.entry.injectState == .pending
        else {
            return nil
        }
        guard let bridge = activeVMBridge else {
            updateInjectState(entryId: entryId, state: .failed)
            return nil
        }
        return bridge
    }

    /// Reconcile an inbound `session/update` `user_message` delivery
    /// against the local optimistic bubble. Returns `true` when a
    /// matching pending bubble was found and flipped to `.delivered`;
    /// `false` when there's no local bubble for this messageId, in
    /// which case the caller should leave the host-side handling
    /// unchanged (the message was injected by another surface, or the
    /// host crashed and lost its mapping).
    @discardableResult
    func reconcileDeliveredUserMessage(messageId: String, content: String? = nil) -> Bool {
        guard let entry = tree.nodes.first(where: {
            $0.value.entry.id.uuidString == messageId || $0.value.entry.injectMessageId == messageId
        }) else {
            return false
        }
        tree.updateEntry(id: entry.key) { deliveredEntry in
            if let content, !content.isEmpty {
                deliveredEntry.text = content
            }
            if deliveredEntry.injectMessageId != nil { deliveredEntry.injectState = .delivered }
        }
        return true
    }

    private static let steeringSentNotice = "Sent to the running agent — it will see this at the next step."

    private func appendMidTurnSteeringNotice(delivered: Bool) {
        let notice = delivered
            ? Self.steeringSentNotice
            : "Added to the transcript, but the running agent is not ready for steering yet."
        var noticeEntry = ChatEntry(kind: .assistantText, text: notice)
        noticeEntry.origin = .system
        noticeEntry.stream = .activity
        tree.append(entry: noticeEntry, parentId: nil)
    }

    /// Cancel the current agent operation
    @discardableResult
    func cancelCurrentOperation(ifExecutionID executionID: UUID) -> Bool {
        guard executionID == executionGeneration, isProcessing || admittingTurn else { return false }
        cancelCurrentOperation()
        return true
    }

    func cancelCurrentOperation() {
        runtimeState.activePresentationDelegate?.preserveStoppedTurnInLog()
        runtimeState.activePresentationDelegate = nil
        pauseMonitorDelivery()
        deferredProjectPromptID = nil
        let listed = Set(runtimeState.stoppedMessages.map(\.entryId))
        runtimeState.stoppedMessages += pendingSteeringEntries.filter { !listed.contains($0.id) }.map { StoppedMessage(entryId: $0.id) }
        // No transcript line: the reply ends where it stopped and the idle
        // composer says the turn is over.
        executionGeneration = UUID()
        activeVMGeneration = nil
        notebookMilestoneTask?.cancel()
        notebookMilestoneTask = nil
        // Cancelling clears `isProcessing` and the agent task without appending
        // any conversation entry, so from a post-mortem it is indistinguishable
        // from a turn that ended on its own. Say so, once, at the moment it
        // happens (bc#6931).
        conversationMessagingLogger.info(
            "[Conversation] cancelCurrentOperation isProcessing=\(self.isProcessing, privacy: .public)"
        )

        isCancelling = true
        if isProcessing { runtimeState.activeTranscriptHost?.requestTranscriptStop() }
        runtimeState.activeTranscriptHost = nil
        activeVMBridge?.cancel()
        runtimeState.activeExecutionState = nil
        agentTask?.cancel()
        abandonTurnAdmission()
        isProcessing = false
        agentProgress = nil

        // Resume any pending user question continuation to prevent leak
        if let continuation = plannerQuestionContinuation {
            pendingPlannerQuestion = nil
            plannerQuestionContinuation = nil
            continuation.resume(returning: nil)
        }

        // Drain any parked tool-approval continuation. The host dispatches
        // session/request_permission on an untracked Task that suspends in
        // ApprovalQueue.decision(for:); cancelling the run never resolves it,
        // so without this the awaiting Task + continuation leak. Mirrors the
        // question-continuation drain above. Session grants are intentionally
        // preserved — cancelling a turn is not a new conversation.
        let queue = approvalQueue
        Task { await queue.clearAll(reason: "Agent cancelled") }
    }

    /// Releases a send still waiting on its prompt hooks. Its staged inputs
    /// went with its cancelled task; a `startTurn` caller hears it was not
    /// admitted. Every path that cancels `agentTask` calls this, so a hung or
    /// abandoned hook cannot hold the composer.
    func abandonTurnAdmission() {
        if let pending = pendingCanonicalAcceptance {
            completeCanonicalAcceptance(messageID: pending.id, accepted: false)
        }
        pendingUserMessageID = nil
        guard admittingTurn else { return }
        admittingTurn = false
        let callback = pendingTurnAdmission
        pendingTurnAdmission = nil
        callback?(false)
    }

    /// Starts a new turn with images and typed content blocks, staging them
    /// only when this send will start one. Returns false, staging nothing,
    /// when the conversation would route the text elsewhere: no provider, a
    /// turn already running, an open question, a slash command, or a remote
    /// agent session.
    /// `onAdmission` reports, once, whether prompt hooks let the turn begin.
    @discardableResult
    func startTurn(
        _ text: String,
        images: [Data],
        contentBlocks: [HarnValue],
        messageID: UUID? = nil,
        onCanonicalAcceptance: ((Bool) -> Void)? = nil,
        onAdmission: ((Bool) -> Void)? = nil
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prompt hooks run before `isProcessing` flips; `admittingTurn` covers
        // that window so a second caller cannot overwrite staged inputs.
        guard provider != nil,
              !isProcessing,
              !admittingTurn,
              !isBeingDeleted,
              pendingPlannerQuestion == nil,
              pendingChatDebugLaunch == nil,
              !trimmed.isEmpty || !images.isEmpty,
              !trimmed.hasPrefix("/") else { return false }
        pendingImages = images
        pendingPromptContentBlocks = contentBlocks
        pendingTurnAdmission = onAdmission ?? { _ in }
        pendingUserMessageID = messageID
        if let messageID, let onCanonicalAcceptance {
            pendingCanonicalAcceptance = (messageID, onCanonicalAcceptance)
        }
        sendMessage(text)
        return true
    }

    /// Send a message with optional image attachments
    /// Images attach only to a send that starts a turn. Otherwise the text is
    /// routed as usual (a steer while a turn runs) and the person is told the
    /// images were not attached, rather than having them ride along with a
    /// later, unrelated message.
    func sendMessageWithImages(_ text: String, images: [Data]) {
        if images.isEmpty || startTurn(text, images: images, contentBlocks: []) {
            if images.isEmpty { sendMessage(text) }
            return
        }
        var notice = ChatEntry(
            kind: .assistantText,
            text: "Images weren't attached: they can only start a new turn. Send them again when the agent is idle."
        )
        notice.origin = .system
        notice.stream = .conversation
        tree.append(entry: notice, parentId: nil)
        sendMessage(text)
    }

}

/// When a message typed mid-turn reaches the running agent.
enum MidTurnDelivery: Equatable {
    /// At the turn's next safe point.
    case afterStep
    /// End the running turn now; the message opens the next one.
    case now
}

private enum SteeringPayload {
    case text(String)
    case blocks([ACPValue])
}
