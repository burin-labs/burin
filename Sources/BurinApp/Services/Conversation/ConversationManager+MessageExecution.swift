// ConversationManager+MessageExecution.swift
// Hook-aware message execution and prompt-history assembly.

import Foundation
import BurinCore

extension ConversationManager {
    func executeMessage(_ text: String) {
        // One send at a time owns the staged inputs while its hooks run,
        // whichever path called in.
        guard !admittingTurn else { return }
        guard !isApplyingTurnRewind else {
            appendTurnRewindNotice(L10n.Rewind.waitBeforeSending)
            return
        }
        admittingTurn = true
        executionGeneration = UUID()
        acceptAssistantTurn(task: text)
        _ = trustForReply()
        activeExecutionRequestIDs = Set(pendingUserMessageID.map { [$0] } ?? [])
        // This send owns what is staged now; anything staged while its hooks
        // run belongs to the next send.
        let staged = takeStagedTurnInputs()
        let hookRequest = HookExecutionRequest(event: .userPromptSubmit, payload: userPromptHookPayload(text: text))
        agentTask = Task { @MainActor in
            let hookResponse = await HooksService.shared.executeHook(hookRequest)

            guard ownsExecution(staged) else { return }
            if let blocked = hookResponse.blockedMessage {
                var entry = ChatEntry(kind: .assistantText, text: "[Hook blocked] \(blocked)")
                entry.origin = .system
                entry.stream = .activity
                tree.append(entry: entry, parentId: nil)
                // The blocked prompt's staged inputs go with it.
                reportTurnAdmission(false)
                return
            }

            // Stop during the hook already released the reservation and
            // answered the caller; the hook's late result must not start a turn.
            guard ownsExecution(staged) else { return }
            await beginMessageExecution(text, staged: staged, hookReminders: hookResponse.reminders)
        }
    }

    private func beginMessageExecution(
        _ text: String,
        staged: StagedTurnInputs,
        hookReminders: [ReminderSpec]
    ) async {
        guard ownsExecution(staged) else { return }
        resumeMonitorDelivery()
        ensureSavedConversation()
        var userEntry = ChatEntry(id: staged.userMessageID ?? UUID(), kind: .userMessage, text: text)
        activeExecutionRequestIDs.insert(userEntry.id)
        // An approval's message is the host's, not the user's words: the plan
        // card already shows the approval, so no bubble repeats it.
        if case .approved = currentAcceptedAssistantTurn?.planHandoff {
            userEntry.origin = .system
        } else {
            userEntry.origin = .ideUser
        }
        userEntry.stream = .conversation
        userEntry.displayText = staged.displayText
        userEntry.userTurnContent = assemblePrompt(text, staged: staged)
        tree.append(entry: userEntry, parentId: nil)
        appendConversationLogEntry(userEntry)
        // Disable duplicate submissions while turn preparation awaits.
        runtimeState.activeExecutionState = .localStarting
        isProcessing = true
        isCancelling = false
        reportTurnAdmission(true)
        let stored = await saveBeforeTurn(userEntry)
        // Stop can interrupt preparation before the turn has a chance to
        // store the message. Only the original chat can offer to send it again.
        defer {
            if !stored && !ownsExecution(staged) && staged.projectRoot == projectRoot
                && staged.conversationID == draftConversationID && !isBeingDeleted,
               let entry = tree.nodes[userEntry.id]?.entry, entry.origin == .ideUser,
               entry.historyAnchor == nil, entry.callerMessageId == nil {
                markUnsent(userEntry.id)
            }
        }
        guard ownsExecution(staged) else { return }
        let siblingProjectReminders = await siblingProjectIndexService.reminders(
            forMessage: text,
            workspaceRoot: projectRoot,
            settings: SiblingProjectDetectionSettings.load(defaults: userDefaults)
        )
        guard ownsExecution(staged) else {
            guard staged.projectRoot == projectRoot, staged.conversationID == draftConversationID,
                  staged.executionGeneration == executionGeneration else { return }
            isProcessing = false
            isCancelling = false
            if let pending = pendingCanonicalAcceptance { completeCanonicalAcceptance(messageID: pending.id, accepted: false) }
            return
        }
        // Clear the previous turn's sitrep card so the new turn starts fresh.
        sitrepCard = nil
        PendingEditsManager.shared.beginReviewTurn()

        let preSessionReminders = hookReminders + siblingProjectReminders

        agentTask = Task {
            // Host reminders flow into the next VM start via
            // `session/remind` so they land as lifecycle events instead
            // of mutating the user message.
            await runAgentLoop(
                preSessionReminders: preSessionReminders, userEntryID: userEntry.id,
                delivery: stored ? .continueSaved : .send
            )
            await keepIfUnsent(userEntry.id)
            guard staged.conversationID == draftConversationID, staged.executionGeneration == executionGeneration else { return }
            isProcessing = false
            isCancelling = false
            if let pending = pendingCanonicalAcceptance { completeCanonicalAcceptance(messageID: pending.id, accepted: false) }
        }
    }

    /// Ends the admission window and answers a `startTurn` caller once the
    /// prompt hooks have decided.
    private func reportTurnAdmission(_ admitted: Bool) {
        admittingTurn = false
        if !admitted { replyTrust = nil }
        let callback = pendingTurnAdmission
        pendingTurnAdmission = nil
        callback?(admitted)
        if !admitted, let pending = pendingCanonicalAcceptance {
            completeCanonicalAcceptance(messageID: pending.id, accepted: false)
            pendingUserMessageID = nil
        }
    }

    /// The images, MCP resource, and typed content blocks a send takes when
    /// it starts.
    struct StagedTurnInputs {
        let projectRoot: String
        let conversationID: UUID
        let executionGeneration: UUID
        let userMessageID: UUID?
        var images: [Data]
        var resourceContent: String?
        var contentBlocks: [HarnValue]
        var displayText: String?
    }

    /// Moves the staged inputs out of the shared composer state.
    func takeStagedTurnInputs() -> StagedTurnInputs {
        let staged = StagedTurnInputs(projectRoot: projectRoot, conversationID: draftConversationID, executionGeneration: executionGeneration, userMessageID: pendingUserMessageID, images: pendingImages, resourceContent: pendingResourceContent, contentBlocks: pendingPromptContentBlocks, displayText: pendingDisplayText)
        pendingUserMessageID = nil
        pendingImages = []
        pendingResourceContent = nil
        pendingPromptContentBlocks = []
        pendingDisplayText = nil
        return staged
    }

    private func ownsExecution(_ staged: StagedTurnInputs) -> Bool {
        !Task.isCancelled && staged.projectRoot == projectRoot && staged.conversationID == draftConversationID
            && staged.executionGeneration == executionGeneration
    }

    /// Builds this turn's prompt and history entry from the inputs it took at
    /// send time. Anything staged since is set aside and restored, all on the
    /// main actor with no suspension in between.
    func assemblePrompt(_ text: String, staged: StagedTurnInputs) -> UserTurnContent {
        let later = takeStagedTurnInputs()
        defer { pendingUserMessageID = later.userMessageID }
        pendingImages = staged.images
        pendingResourceContent = staged.resourceContent
        pendingPromptContentBlocks = staged.contentBlocks
        let messageText = buildMessageText(text)
        appendMessageToHistory(messageText)
        let content = UserTurnContent(prompt: messageText, attachments: consumePendingPromptImageContent())
        pendingImages = later.images
        pendingResourceContent = later.resourceContent
        pendingPromptContentBlocks = later.contentBlocks
        return content
    }

    // MARK: - Message Building Helpers

    func buildMessageText(_ text: String) -> String {
        var messageText = text

        if !loadedSkillPrompts.isEmpty {
            let renderedSkills = loadedSkillPrompts.joined(separator: "\n\n")
            messageText = "[Loaded Skills]\n\(renderedSkills)\n\n\(messageText)"
        }

        // Explicit user attachments remain part of the conversation payload.
        // Automatic editor/project context is assembled inside Harn over ACP.
        if let resourceContent = pendingResourceContent {
            messageText = "[Attached MCP Resource]\n\(resourceContent)\n\n\(messageText)"
            pendingResourceContent = nil
        }

        return messageText
    }

    func userPromptHookPayload(text: String) -> [String: Any] {
        [
            "session_id": representedSessionID ?? draftConversationID.uuidString,
            "transcript_path": "",
            "cwd": projectRoot,
            "permission_mode": chatMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.userPromptSubmit.rawValue,
            "prompt": text
        ]
    }

    func appendMessageToHistory(_ messageText: String) {
        pendingPromptImageContent.removeAll()
        pendingPromptImageContent = pendingImages.map(promptImageContentBlock) + pendingPromptContentBlocks
        pendingImages = []
        pendingPromptContentBlocks = []
        let content = UserTurnContent(prompt: messageText, attachments: pendingPromptImageContent)
        messageHistory.append(content.historyMessage)
    }

    /// The first attempt's prompt blocks, or nil when the bare `task` text is
    /// the whole prompt. `prompt` is the model-facing text from
    /// `buildMessageText`; it differs from `task`, the user's bubble, when
    /// loaded skills or an attached resource are prefixed.
    func initialPromptContent(
        for task: String,
        prompt: String? = nil,
        imageBlocks: [HarnValue]? = nil
    ) -> [HarnValue]? {
        let blocks = imageBlocks ?? pendingPromptImageContent
        let text = prompt ?? task
        guard !blocks.isEmpty || text != task else { return nil }
        return blocks + [
            .dict([
                "type": .string("text"),
                "text": .string(text)
            ])
        ]
    }

    func consumePendingPromptImageContent() -> [HarnValue] {
        let blocks = pendingPromptImageContent
        pendingPromptImageContent.removeAll()
        return blocks
    }

    private func promptImageContentBlock(data: Data) -> HarnValue {
        .dict([
            "type": .string("image"),
            "media_type": .string("image/png"),
            "base64": .string(data.base64EncodedString())
        ])
    }

}
