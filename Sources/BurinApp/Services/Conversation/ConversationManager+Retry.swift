//
//  ConversationManager+Retry.swift
//  burin
//
//  Conversation retry and rollback helpers.
//

import Foundation

extension ConversationManager {
    /// Continue an unanswered message or replace the newest answer.
    func retryLastResponse() {
        guard !isProcessing, !isBeingDeleted else { return }

        let path = tree.activePath()
        guard let lastUserNode = path.last(where: { $0.entry.kind == .userMessage }) else { return }

        while let last = messageHistory.last,
              (last["role"] as? String) != "user" {
            messageHistory.removeLast()
        }

        let entry = lastUserNode.entry
        let delivery: PromptDelivery
        if isUnanswered(entry) {
            delivery = .continueSaved
        } else if let boundary = entry.callerMessageId {
            delivery = .replaceAnswer(before: boundary)
        } else {
            delivery = .send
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
            await runAgentLoop(userEntryID: lastUserNode.id, delivery: delivery)
            await keepIfUnsent(lastUserNode.id)
            guard ownerGeneration == executionGeneration else { return }
            isProcessing = false
        }
    }

    /// A retry always sends the newest message again, so only that message has
    /// it while it is unsent, and the newest answer otherwise.
    func canRetry(_ entry: ChatEntry) -> Bool {
        guard !isProcessing else { return false }
        if let newest = tree.lastActiveNode(where: { $0.entry.kind == .userMessage }),
           missingReply(to: newest.entry) != nil { return newest.id == entry.id }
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
              path[index].origin == .ideUser,
              path[(index + 1)...].allSatisfy({ $0.notice != nil || $0.stream != .conversation }) else { return }
        let stored = path[index].historyAnchor != nil || path[index].callerMessageId != nil
        if !stored { markUnsent(entryID) }
        guard let session = representedSessionID else { return }
        guard await chatHistory.isDeletedFromStore(session), generation == executionGeneration else { return }
        // The list drops a deleted chat unless it still holds unsent text.
        if stored { markUnsent(entryID) }
        await chatHistory.loadConversations()
        guard generation == executionGeneration, representedSessionID == session,
              let unsent = tree.nodes[entryID]?.entry else { return }
        entries = [unsent, .turnOutcomeNotice(L10n.Chat.deletedElsewhere, level: .error)]
        restoreCanonicalTranscript(entries, sessionID: nil, conversationID: savedChatID)
        rebuildMessageHistory()
        updateContextUsage()
    }

    private func markUnsent(_ entryID: UUID) {
        tree.updateEntry(id: entryID) {
            $0.isUnsent = true
            $0.historyAnchor = nil
            $0.callerMessageId = nil
        }
        if let chat = savedChatID { chatHistory.saveEntries(entries, for: chat) }
    }

    /// A retry repeats the last message, so only the newest stop offers one.
    func offersRetry(at entry: ChatEntry) -> Bool {
        func offersModel(_ entry: ChatEntry) -> Bool { entry.notice?.remedies.contains(.otherModel) == true }
        guard !isProcessing, offersModel(entry) else { return false }
        return entries.last { $0.kind == .userMessage || offersModel($0) }?.id == entry.id
    }

    /// Roll back the conversation to a specific entry, removing everything after it.
    func rollbackTo(entryId: UUID) {
        guard !isProcessing else { return }
        tree.rollbackTo(nodeId: entryId)
        rebuildMessageHistory()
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
