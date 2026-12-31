//
//  DispatcherRouterService.swift
//  burin
//

import BurinCore
import Foundation

enum DispatcherDecisionKind: String, Codable {
    case `continue`
    case new
    case ask
    case delegate
}

struct DispatcherRoutingDecision: Codable, Equatable {
    var decision: DispatcherDecisionKind
    var targetSessionId: UUID?
    var title: String
    var reason: String
    var alternativesConsidered: [String]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case decision, targetSessionId, title, reason, alternativesConsidered
    }

    init(
        decision: DispatcherDecisionKind,
        targetSessionId: UUID? = nil,
        title: String = "",
        reason: String = "",
        alternativesConsidered: [String] = []
    ) {
        self.decision = decision
        self.targetSessionId = targetSessionId
        self.title = title
        self.reason = reason
        self.alternativesConsidered = alternativesConsidered
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decision = try container.decode(DispatcherDecisionKind.self, forKey: .decision)
        let rawTarget = try container.decodeIfPresent(String.self, forKey: .targetSessionId) ?? ""
        targetSessionId = UUID(uuidString: rawTarget)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        alternativesConsidered = try container.decodeIfPresent([String].self, forKey: .alternativesConsidered) ?? []
    }
}

struct DispatcherSessionSummary: Equatable {
    var id: UUID
    var title: String
    var summary: String
    var lastUserMessage: String
    var updatedAt: Date

    init(conversation: SavedConversation) {
        id = conversation.id
        title = conversation.title
        summary = conversation.dispatcherSummary ?? ""
        lastUserMessage = conversation.messages.last(where: { $0.kind == "user" })?.text ?? ""
        updatedAt = conversation.updatedAt
    }

    var harnValue: HarnValue {
        .dict([
            "id": .string(id.uuidString),
            "title": .string(title),
            "summary": .string(summary),
            "last_user_message": .string(lastUserMessage),
            "updated_at": .string(SharedISO8601.string(from: updatedAt))
        ])
    }
}

struct DispatcherRouterService {
    func route(
        message: String,
        activeConversationId: UUID?,
        conversations: [SavedConversation],
        projectRoot: String
    ) async -> DispatcherRoutingDecision {
        let sessions = conversations.map(DispatcherSessionSummary.init(conversation:))
        guard !projectRoot.isEmpty else {
            return fallbackDecision(message: message, activeConversationId: activeConversationId, sessions: sessions)
        }

        let input = HarnValue.dict([
            "message": .string(message),
            "active_session_id": .string(activeConversationId?.uuidString ?? ""),
            "sessions": .list(sessions.map(\.harnValue))
        ])
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        guard let raw = try? await runner.run(pipeline: "mode/dispatcher", input: input, timeout: 1),
              let data = raw.data(using: .utf8),
              let decision = try? JSONDecoder().decode(DispatcherRoutingDecision.self, from: data)
        else {
            return fallbackDecision(message: message, activeConversationId: activeConversationId, sessions: sessions)
        }
        return decision
    }

    func summarize(
        conversationId: UUID,
        title: String,
        previousSummary: String,
        entries: [ChatEntry],
        projectRoot: String
    ) async -> String? {
        guard !projectRoot.isEmpty else { return nil }
        let visibleMessages = entries.suffix(12).compactMap { entry -> HarnValue? in
            switch entry.kind {
            case .userMessage:
                return .dict(["role": .string("user"), "text": .string(entry.text)])
            case .assistantText, .plannerQuestion, .plannerPlan:
                guard entry.stream == .conversation, entry.notice == nil else { return nil }
                guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return .dict(["role": .string("assistant"), "text": .string(entry.text)])
            case .toolCall, .thinkingStep, .subAgentActivity, .explorationResult, .pipelinePhase,
                 .artifact:
                return nil
            }
        }
        let lastUserMessage = entries.last(where: { $0.kind == .userMessage })?.text ?? ""
        let input = HarnValue.dict([
            "session_id": .string(conversationId.uuidString),
            "title": .string(title),
            "previous_summary": .string(previousSummary),
            "last_user_message": .string(lastUserMessage),
            "updated_at": .string(SharedISO8601.string(from: Date())),
            "messages": .list(Array(visibleMessages))
        ])
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        return try? await runner.run(pipeline: "lib/agent/summarize-session", input: input, timeout: 2)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fallbackDecision(
        message: String,
        activeConversationId: UUID?,
        sessions: [DispatcherSessionSummary]
    ) -> DispatcherRoutingDecision {
        if startsNewTopic(message) || sessions.isEmpty {
            return DispatcherRoutingDecision(
                decision: .new,
                title: fallbackTitle(for: message),
                reason: sessions.isEmpty ? "No existing sessions are available." : "The message explicitly starts a new topic.",
                alternativesConsidered: sessions.map(\.title)
            )
        }
        if sessions.count == 1, let only = sessions.first {
            return DispatcherRoutingDecision(
                decision: .continue,
                targetSessionId: only.id,
                title: only.title,
                reason: "Only one existing session is available.",
                alternativesConsidered: sessions.map(\.title)
            )
        }
        return DispatcherRoutingDecision(
            decision: .ask,
            targetSessionId: activeConversationId,
            title: sessions.first(where: { $0.id == activeConversationId })?.title ?? "",
            reason: "The router was unavailable, and multiple sessions exist.",
            alternativesConsidered: sessions.map(\.title)
        )
    }

    private func startsNewTopic(_ message: String) -> Bool {
        let lower = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("new topic")
            || lower.hasPrefix("different topic")
            || lower.hasPrefix("start a new")
            || lower.hasPrefix("separate question")
            || lower.hasPrefix("unrelated")
    }

    private func fallbackTitle(for message: String) -> String {
        let words = message
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 }
            .prefix(5)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? SessionTitleNaming.placeholder : words.joined(separator: " ")
    }
}

@MainActor
enum DispatcherConversationController {
    static func saveCurrent(conversation: ConversationManager, chatHistory: ChatHistoryService) {
        guard let id = conversation.savedConversationID ?? chatHistory.activeConversationId else { return }
        let lastRunRecordPath = conversation.runtimeState.pipelineTrace?.runRecord?.absolutePath
            ?? conversation.currentRunRecordPath
        conversation.currentRunRecordPath = lastRunRecordPath
        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: conversation.runtimeState.pipelineTrace,
            transcriptStore: conversation.transcriptStore,
            existing: chatHistory.conversation(id: id)?.children
        )
        chatHistory.saveEntriesImmediately(
            conversation.entries,
            for: id,
            tokenCount: conversation.runtimeState.estimatedTokensUsed,
            lastRunRecordPath: lastRunRecordPath,
            children: children
        )
    }

    static func createNew(
        conversation: ConversationManager,
        chatHistory: ChatHistoryService,
        title: String
    ) {
        saveCurrent(conversation: conversation, chatHistory: chatHistory)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        chatHistory.createConversation(
            title: trimmedTitle.isEmpty ? SessionTitleNaming.placeholder : trimmedTitle
        )
        conversation.clearConversation()
    }

    static func restore(
        conversation: ConversationManager,
        chatHistory: ChatHistoryService,
        id: UUID
    ) {
        guard id != chatHistory.activeConversationId else { return }
        saveCurrent(conversation: conversation, chatHistory: chatHistory)
        chatHistory.activeConversationId = id
        conversation.clearConversation()
        conversation.currentRunRecordPath = chatHistory.restoreRunRecordPath(for: id)
        conversation.entries = chatHistory.restoreEntries(for: id)
        conversation.restoreCanonicalTranscript(conversation.entries, sessionID: chatHistory.conversation(id: id)?.history.harnSessionId, conversationID: id)
        conversation.rebuildMessageHistory()
        conversation.updateContextUsage()
        conversation.restoreCheckpointedSubagents(chatHistory.conversation(id: id)?.children)
        conversation.taskState.restore(
            trace: conversation.runtimeState.pipelineTrace,
            runRecordPath: conversation.currentRunRecordPath,
            projectRoot: conversation.projectRoot
        )
    }
}
