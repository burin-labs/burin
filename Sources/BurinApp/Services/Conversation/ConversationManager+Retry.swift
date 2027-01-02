//
//  ConversationManager+Retry.swift
//  burin
//
//  Conversation retry helpers.
//

import Foundation

extension ConversationManager {
    /// Send the newest message again. The new answer follows the old one.
    func retryLastResponse() {
        guard !isProcessing, !isBeingDeleted else { return }

        let path = tree.activePath()
        guard let lastUserNode = path.last(where: { $0.entry.kind == .userMessage }) else { return }

        while let last = messageHistory.last,
              (last["role"] as? String) != "user" {
            messageHistory.removeLast()
        }

        tree.updateEntry(id: lastUserNode.id) { $0.isUnsent = false }

        // Clear the previous turn's sitrep card so the retry starts fresh.
        sitrepCard = nil
        executionGeneration = UUID()
        acceptAssistantTurn(task: lastUserNode.entry.text)
        activeExecutionRequestIDs = [lastUserNode.id]
        let ownerGeneration = executionGeneration
        runtimeState.activeExecutionState = .localStarting
        isProcessing = true
        isCancelling = false

        agentTask = Task {
            await runAgentLoop(userEntryID: lastUserNode.id)
            await keepIfUnsent(lastUserNode.id)
            guard ownerGeneration == executionGeneration else { return }
            isProcessing = false
        }
    }

    /// A retry always sends the newest message again, so only that message has
    /// it while it is unsent, and the newest answer otherwise.
    func canRetry(_ entry: ChatEntry) -> Bool {
        guard !isProcessing else { return false }
        if let newest = entries.last(where: { $0.kind == .userMessage }), newest.isUnsent { return newest.id == entry.id }
        return entry.kind == .assistantText && entry.id == tree.lastActiveNode {
            $0.entry.kind == .assistantText && $0.entry.stream == .conversation && !$0.entry.isInternalStep
                && $0.entry.advisoryKind == nil && !$0.entry.isUncheckedFinishNotice
        }?.id
    }

    /// A turn can be refused before Harn takes its message, which is then in no
    /// store. The chat keeps it, marked, and the person can send it again.
    func keepIfUnsent(_ entryID: UUID) async {
        let generation = executionGeneration
        // The turn's own updates are on the main queue, ahead of this.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        let path = tree.activePath().map(\.entry)
        guard !Task.isCancelled, !isCancelling, generation == executionGeneration,
              let index = path.firstIndex(where: { $0.id == entryID }),
              path[index].historyAnchor == nil, path[index].origin == .ideUser,
              path[(index + 1)...].allSatisfy({ $0.notice != nil || $0.stream != .conversation }) else { return }
        tree.updateEntry(id: entryID) { $0.isUnsent = true }
        if let chat = savedChatID { chatHistory.saveEntries(entries, for: chat) }
        guard let session = representedSessionID else { return }
        // The refusal may be because the chat was deleted elsewhere.
        await chatHistory.loadConversations()
        guard generation == executionGeneration, representedSessionID == session,
              !chatHistory.conversations.contains(where: { $0.canonicalSessionID == session }),
              let unsent = tree.nodes[entryID]?.entry else { return }
        entries = [unsent, .turnOutcomeNotice(L10n.Chat.deletedElsewhere, level: .error)]
        restoreCanonicalTranscript(entries, sessionID: nil, conversationID: savedChatID)
        rebuildMessageHistory()
        updateContextUsage()
    }

    /// A retry repeats the last message, so only the newest stop offers one.
    func offersRetry(at entry: ChatEntry) -> Bool {
        func offersModel(_ entry: ChatEntry) -> Bool { entry.notice?.remedies.contains(.otherModel) == true }
        guard !isProcessing, offersModel(entry) else { return false }
        return entries.last { $0.kind == .userMessage || offersModel($0) }?.id == entry.id
    }

    /// Rebuild `messageHistory` from visible conversation entries.
    func rebuildMessageHistory() {
        messageHistory = []
        for entry in entries {
            switch entry.kind {
            case .userMessage:
                messageHistory.append(entry.userTurnContent?.historyMessage
                    ?? ["role": "user", "content": entry.text])
            case .assistantText, .plannerQuestion, .plannerPlan:
                if !entry.text.isEmpty {
                    messageHistory.append(["role": "assistant", "content": entry.text])
                }
            case .toolCall, .thinkingStep, .subAgentActivity, .explorationResult, .pipelinePhase,
                 .artifact:
                break
            }
        }
    }
}
