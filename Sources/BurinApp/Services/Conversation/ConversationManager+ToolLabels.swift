//
//  ConversationManager+ToolLabels.swift
//  burin
//
//  Conversation messages, clearing, and branch navigation.
//

import Foundation
import os
import BurinCore

private let conversationToolLabelsLogger = Logger(subsystem: "com.burin.code", category: "Conversation")

extension ConversationManager {

    // MARK: - Message Management

    func requestFix(filePath: String, line: Int, diagnostic: String) {
        let message = """
        Fix this error in \(URL(fileURLWithPath: filePath).lastPathComponent) at line \(line + 1):

        Error: \(diagnostic)

        Read the file, understand the context, and apply the fix.
        """
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        sendMessage(message, displayText: "Fix with AI, \(fileName):\(line + 1)")
    }

    /// Inject resolved MCP prompt messages into the conversation and run the agent loop.
    /// Prompt messages are converted to user messages with a prompt attribution prefix.
    func sendPromptMessages(_ messages: [(role: String, content: String)], promptName: String) {
        guard provider != nil else { return }

        // Combine all prompt messages into a single user message with attribution
        var combined = "[MCP Prompt: \(promptName)]\n\n"
        for msg in messages {
            if msg.role == "assistant" {
                combined += "[Assistant context]: \(msg.content)\n\n"
            } else {
                combined += msg.content + "\n\n"
            }
        }

        sendMessage(combined.trimmingCharacters(in: .whitespacesAndNewlines), displayText: "MCP prompt, \(promptName)")
    }

    /// `sessionIsGone` after a deletion. The goal went with the session, and a run
    /// to clear it would bring the session back.
    func clearConversation(sessionIsGone: Bool = false) {
        runtimeState.inferenceSpeed = nil
        pendingPlanApproval = false
        pendingPlanHandoff = nil
        acceptedAssistantTurn = nil
        // Clearing while a turn is live discards it and the transcript that
        // would have explained it, leaving no trace of either (bc#6931).
        conversationToolLabelsLogger.info(
            "[Conversation] clearConversation isProcessing=\(self.isProcessing, privacy: .public)"
        )
        // Cancel any in-flight agent work before clearing
        if isProcessing {
            cancelCurrentOperation()
        }
        agentTask?.cancel()
        sessionInputs.reset()
        agentTask = nil
        abandonTurnAdmission()
        isProcessing = false
        isCancelling = false
        agentProgress = nil
        pipelineTrace = nil
        pipelineResultText = nil
        pendingPlannerQuestion = nil
        plannerQuestionContinuation?.resume(returning: nil)
        plannerQuestionContinuation = nil
        if sessionIsGone { activeSessionGoal = nil } else { clearSessionGoalForCurrentConversation() }
        representedSessionID = nil
        draftConversationID = UUID()
        savedConversationID = nil
        conversationLogID = nil
        companionStoreRoot = nil

        tree.clear()
        transcriptStore.apply(.clear)
        messageHistory.removeAll()
        // Staged blocks and blocks already moved into this turn's prompt
        // both belong to the cleared conversation.
        pendingPromptContentBlocks = []
        pendingPromptImageContent = []
        taskState.clear()
        currentRunRecordPath = nil
        currentACPSessionId = nil
        currentHarnRegistrySessionId = nil
        pendingSideChatFork = nil
        pendingSideChatParentRegistryId = nil
        pendingSideChatForkEventIndex = nil
        pendingHandoffReminders = []
        pendingReminderSteers = []
        pendingResourceContent = nil
        loadedSkillNames.removeAll()
        loadedSkillPrompts.removeAll()
        runtimeState.activeSkills = []
        runtimeState.skillStates = []
        runtimeState.lastToolSearch = nil
        clearConversationModelState()
        CostTracker.shared.resetConversation()
        // A cleared or switched pane starts a new transcript, so its next
        // turn announces the resolved guidance again.
        guidanceNoticeTracker.reset()

        // A cleared/new conversation must not inherit the prior one's
        // session-scoped approvals (otherwise "allow for this session" leaks
        // across conversations), and any still-parked approval continuation
        // must be released. clearAll is idempotent if cancelCurrentOperation
        // already drained it above.
        let queue = approvalQueue
        Task {
            await queue.clearAll(reason: "Conversation cleared")
            await queue.clearSessionCache()
        }
    }

    /// Replace the in-memory runtime message history.
    func restoreMessageHistory(_ history: [[String: Any]]) {
        messageHistory = history
    }

    /// Get the current in-memory runtime message history.
    func getMessageHistory() -> [[String: Any]] {
        return messageHistory
    }

    /// Get the project root for external use (e.g. agent context auto-save)
    func getProjectRoot() -> String {
        return projectRoot
    }

    /// Switch to a different branch at a node's parent
    func switchBranch(nodeId: UUID, childIndex: Int) {
        guard !isProcessing else { return }
        // Find the parent of this node and switch its active child
        guard let node = tree.nodes[nodeId], let parentId = node.parentId else { return }
        sessionInputs.reset()
        tree.switchBranch(nodeId: parentId, childIndex: childIndex)
        rebuildMessageHistory()
    }

    /// Get branch info for a node (1-indexed current, total siblings)
    func branchCount(for nodeId: UUID) -> (current: Int, total: Int) {
        tree.branchCount(for: nodeId)
    }
}
