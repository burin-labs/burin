import BurinCompanionKit
import BurinCore
import Foundation

/// Projects the IDE conversation onto the companion's compact entry list.
/// User and assistant prose come from the chat tree, the same source the IDE
/// pane renders, so live messages always appear. Tool calls and thinking come
/// from the canonical `TranscriptStore`, which owns their lifecycle.
@MainActor
enum CompanionTranscriptProjector {
    static let entryLimit = 80
    static let textLimit = 4000

    static func entries(for conversation: ConversationManager) -> [CompanionEntry] {
        var dated: [(Date, CompanionEntry)] = []
        for entry in conversation.transcriptStore.entries {
            switch entry {
            case .thinking(let thinking):
                // Hydration restores canonical diagnostics into the thinking
                // store; retain the chat tree's classification on reconnect.
                if let chat = conversation.tree.nodes[thinking.id]?.entry,
                   chat.isRestoredFromHistory && chat.stream == .internalDebug { continue }
                dated.append((thinking.createdAt, CompanionEntry(id: entry.id, kind: .thinking, text: clip(thinking.text), isStreaming: thinking.isStreaming)))
            case .toolCall(let call):
                let presentation = ToolPresentation.info(for: call.name)
                let running = call.lifecycle != .completed && call.lifecycle != .failed
                dated.append((entry.startedAt, CompanionEntry(
                    id: entry.id,
                    kind: .tool,
                    text: clip(call.error?.message ?? call.title ?? ""),
                    toolName: call.name,
                    label: running ? presentation.actionLabel : presentation.displayLabel,
                    symbol: presentation.iconName,
                    isStreaming: running,
                    isError: call.lifecycle == .failed
                )))
            default:
                continue
            }
        }
        for node in conversation.tree.activePath() {
            let chat = node.entry
            guard chat.stream == .conversation else { continue }
            if let entry = entry(chat) { dated.append((chat.timestamp, entry)) }
        }
        return dated
            .sorted { $0.0 < $1.0 }
            .suffix(entryLimit)
            .map(\.1)
    }

    static func entry(_ chat: ChatEntry) -> CompanionEntry? {
        guard chat.stream != .internalDebug else { return nil }
        let kind: CompanionEntry.Kind
        switch chat.kind {
        case .userMessage: kind = .user
        case .assistantText: kind = .assistant
        case .plannerQuestion: kind = .question
        case .plannerPlan: kind = .plan
        case .toolCall: kind = .tool
        case .thinkingStep: kind = .thinking
        default: return nil
        }
        let tool = chat.toolName.map(ToolPresentation.info)
        return CompanionEntry(id: chat.id.uuidString, kind: kind, text: clip(chat.toolResult ?? chat.text), toolName: chat.toolName, label: tool?.displayLabel, symbol: tool?.iconName, isStreaming: chat.isStreaming, isError: chat.isToolError, delivery: chat.injectState?.rawValue, submissionID: kind == .user ? chat.callerMessageId ?? chat.id.uuidString : nil)
    }

    static func savedPage(_ request: CompanionHistoryRequest, entries: [CompanionEntry], sourceTruncated: Bool) throws -> CompanionHistoryPage {
        let end: Int
        if let beforeID = request.beforeID {
            guard let index = entries.firstIndex(where: { $0.id == beforeID }) else { throw CocoaError(.coderValueNotFound) }
            end = index
        } else { end = entries.count }
        let start = max(0, end - entryLimit)
        return CompanionHistoryPage(requestID: request.id, target: request.target, entries: Array(entries[start..<end]), hasMore: start > 0, sourceTruncated: sourceTruncated)
    }

    private static func clip(_ text: String) -> String {
        text.count > textLimit ? String(text.prefix(textLimit)) + "…" : text
    }
}
