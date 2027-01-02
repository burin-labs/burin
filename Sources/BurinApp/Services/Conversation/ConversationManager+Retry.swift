//
//  ConversationManager+Retry.swift
//  burin
//
//  Conversation retry helpers.
//

import Foundation

extension ConversationManager {
    /// Retry the last assistant response: creates a sibling branch instead of deleting.
    func retryLastResponse() {
        guard !isProcessing else { return }

        let path = tree.activePath()
        guard let lastUserNode = path.last(where: { $0.entry.kind == .userMessage }) else { return }

        while let last = messageHistory.last,
              (last["role"] as? String) != "user" {
            messageHistory.removeLast()
        }

        currentRetryParentId = lastUserNode.id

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
            guard ownerGeneration == executionGeneration else { return }
            isProcessing = false
            currentRetryParentId = nil
        }
    }

    /// Only on the newest answer: a retry always sends the newest message again.
    func canRetry(_ entry: ChatEntry) -> Bool {
        !isProcessing && entry.kind == .assistantText && entry.id == tree.lastActiveNode {
            $0.entry.kind == .assistantText && $0.entry.stream == .conversation && !$0.entry.isInternalStep
                && $0.entry.advisoryKind == nil && !$0.entry.isUncheckedFinishNotice
        }?.id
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
