import BurinCore
import Foundation

extension ConversationManager {
    /// Hydration can finish after the pane opens, including a later authority
    /// response. It may fill an idle projection, never overwrite a live turn or rewind.
    func applyCanonicalHydration(_ context: ChatHistoryService.BindingContext) {
        let history = context.history
        guard usesChatHistorySessionGoal, history === chatHistory, history.isFor(projectRoot),
              history.activeConversationId == context.conversationID else { return }
        let restored = history.restoreEntries(for: context.conversationID)
        guard !restored.isEmpty else { return }
        if history.chatsToReadAgain.contains(context.conversationID) {
            if chatToShowWhole == context.conversationID { readWholeChatAfterTurn(context.conversationID) }
            return
        }
        if !isProcessing, !isApplyingTurnRewind, entries.isEmpty || chatToShowWhole == context.conversationID || (entries.map(\.id) == restored.map(\.id)
            && entries.map(\.text) == restored.map(\.text)) {
            chatToShowWhole = nil
            entries = restored
            restoreCanonicalTranscript(restored, sessionID: history.conversation(id: context.conversationID)?.history.harnSessionId, conversationID: context.conversationID)
            rebuildMessageHistory()
            updateContextUsage()
            return
        }
        // A turn or rewind may start while boundaries are in flight. Attach only
        // the acknowledged history position and message id to matching old
        // rows; preserve all live text, tool progress and ordering.
        for projected in restored {
            guard let anchor = projected.historyAnchor, let callerMessageId = projected.callerMessageId,
                  let current = tree.nodes[projected.id]?.entry,
                  current.kind == .userMessage, current.text == projected.text else { continue }
            tree.updateEntry(id: projected.id) { entry in
                entry.historyAnchor = anchor
                entry.callerMessageId = callerMessageId
            }
        }
    }

    /// The pane shows a turn that began before the chat's earlier messages
    /// arrived. When it ends, read the chat again and show all of it.
    private func readWholeChatAfterTurn(_ id: UUID) {
        let history = chatHistory
        Task { [weak self] in
            while let self, self.isProcessing || self.admittingTurn || history.hydratingChats.contains(id) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard self != nil, history.chatsToReadAgain.remove(id) != nil else { return }
            history.hydrateChats([id])
        }
    }

    /// The saved chat this transcript belongs to, for everything that reads or
    /// writes one. A side chat belongs to none, whatever chat is selected.
    var savedChatID: UUID? {
        guard usesChatHistorySessionGoal else { return nil }
        return savedConversationID ?? chatHistory.activeConversationId
    }

    /// The pane is about to show another chat, or none.
    func leaveChat() {
        draftConversationID = UUID()
        activeSessionGoal = nil
    }

    /// Asks for something and shows the answer, unless the pane has moved on to
    /// another chat by then. Everything a pane shows late goes through here.
    @discardableResult
    func answer<Answer>(
        from ask: @escaping @MainActor () async -> Answer,
        show: @escaping @MainActor (Answer) -> Void
    ) -> Task<Void, Never> {
        let chat = draftConversationID
        return Task { @MainActor [weak self] in
            let answer = await ask()
            guard chat == self?.draftConversationID else { return }
            show(answer)
        }
    }

    /// Lets go of a deleted chat, in the main pane, a side pane or another window.
    /// A running turn stops first: it would write the chat back.
    func followDeletion(_ deletion: ChatHistoryService.Deletion) {
        if deletion.stage == .started {
            // A goal written after the deletion would bring the chat back.
            let ids = [deletion.sessionID, deletion.chatID?.uuidString].compactMap { $0 }
            deletion.goalWrites += Self.sessionGoalWrites
                .filter { ids.isEmpty || ids.contains($0.key) }.map(\.value)
        }
        if let chat = deletion.chatID {
            let showsSession = deletion.sessionID.map { $0 == representedSessionID } ?? false
            guard showsSession || savedChatID == chat else { return }
        }
        switch deletion.stage {
        case .started:
            // Commands held for the end of the turn would run on this session.
            deferredSessionGoalCommands = []
            if isProcessing || admittingTurn {
                if let agentTask { deletion.stoppedTurns.append(agentTask) }
                cancelCurrentOperation()
            }
        case .finished: clearConversation()
        }
    }

    /// Give a message a saved chat to land in. Without one, neither the pane's
    /// save nor the runtime's session has a row, and the reply is lost.
    func ensureSavedConversation() {
        let history = chatHistory
        guard usesChatHistorySessionGoal, history.isFor(projectRoot) else { return }
        if let selected = history.activeConversationId {
            savedConversationID = savedConversationID ?? selected
            if history.noteTurnBeganBeforeMessagesArrived(in: savedConversationID ?? selected) {
                chatToShowWhole = savedConversationID
            }
        } else {
            savedConversationID = history.createConversation()
        }
    }

    /// Adopt the selected session before asynchronous transcript loading begins.
    func prepareTranscriptRestore(sessionID: String?, conversationID: UUID? = nil) {
        // Another window can move the selection, and then nothing cleared the pane.
        let showsAnotherChat = savedConversationID.map { $0 != conversationID ?? $0 } ?? false
        let leavesSession = representedSessionID.map { $0 != sessionID } ?? false
        if showsAnotherChat || leavesSession { leaveChat() }
        if let conversationID { savedConversationID = conversationID }
        let sessionChanged = representedSessionID != sessionID
        if representedSessionID != sessionID {
            sessionInputs.reset()
        }
        if representedSessionID != sessionID || sessionID == nil {
            runtimeState.inferenceSpeed = nil
        }
        representedSessionID = sessionID
        conversationLogID = conversationID?.uuidString ?? (sessionChanged ? sessionID : conversationLogID)
    }

    /// Rehydrate the native timeline from the same canonical rows used to
    /// restore chat prose. This keeps restart/switch behavior from splitting
    /// messages and tool lifecycle across two unrelated persistence paths.
    func restoreCanonicalTranscript(_ restoredEntries: [ChatEntry], sessionID: String?, conversationID: UUID? = nil) {
        prepareTranscriptRestore(sessionID: sessionID, conversationID: conversationID)
        transcriptStore.apply(.clear)
        for entry in restoredEntries {
            switch entry.kind {
            case .userMessage:
                transcriptStore.apply(
                    .appendUserMessage(id: entry.id, text: entry.text, createdAt: entry.timestamp)
                )
            case .assistantText, .plannerQuestion, .plannerPlan:
                transcriptStore.apply(
                    .beginAssistantText(
                        id: entry.id,
                        initial: entry.text,
                        createdAt: entry.timestamp
                    )
                )
                transcriptStore.apply(.finishAssistantText(id: entry.id))
            case .thinkingStep, .pipelinePhase:
                transcriptStore.apply(
                    .beginThinking(id: entry.id, initial: entry.text, createdAt: entry.timestamp)
                )
                transcriptStore.apply(.finishThinking(id: entry.id))
            case .toolCall:
                let toolCallID = entry.id.uuidString
                let lifecycle: ToolCallLifecycle = entry.isToolError ? .failed : .completed
                let endedAt = chatHistoryToolEndedAt(for: entry.id) ?? entry.timestamp
                transcriptStore.apply(
                    .beginToolCall(
                        toolCallId: toolCallID,
                        name: entry.toolName ?? entry.text,
                        kind: nil,
                        lifecycle: lifecycle,
                        startedAt: entry.timestamp
                    )
                )
                transcriptStore.apply(
                    .updateToolCall(
                        toolCallId: toolCallID,
                        patch: ToolCallPatch(
                            rawInput: Self.acpValue(entry.toolInputJson),
                            rawOutput: Self.acpValue(entry.toolResult),
                            error: entry.isToolError
                                ? ToolCallError(
                                    rawCategory: nil,
                                    message: entry.toolResult ?? "Tool failed"
                                )
                                : nil,
                            endedAt: endedAt
                        )
                    )
                )
                transcriptStore.apply(
                    .finishToolCall(
                        toolCallId: toolCallID,
                        lifecycle: lifecycle,
                        endedAt: endedAt
                    )
                )
            case .subAgentActivity, .explorationResult, .artifact:
                continue
            }
        }
    }

    private func chatHistoryToolEndedAt(for entryID: UUID) -> Date? {
        guard let conversationID = savedChatID else {
            return nil
        }
        return chatHistory
            .conversation(id: conversationID)?
            .messages
            .first(where: { $0.id == entryID })?
            .toolEndedAt
    }

    private static func acpValue(_ text: String?) -> ACPValue? {
        guard let text = text?.trimmedNonEmpty else { return nil }
        if let data = text.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ACPValue.self, from: data) {
            return decoded
        }
        return .string(text)
    }
}
