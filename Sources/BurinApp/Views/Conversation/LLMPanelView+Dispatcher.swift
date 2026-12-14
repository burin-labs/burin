//
//  LLMPanelView+Dispatcher.swift
//  burin
//

import Foundation
import BurinCore

extension LLMPanelView {
    func dispatchOrSend(
        text: String,
        images: [Data]
    ) {
        guard dispatcherMode else {
            sendResolvedMessage(text: text, images: images)
            return
        }

        Task { @MainActor in
            dispatcherIsRouting = true
            let decision = await DispatcherRouterService().route(
                message: text,
                activeConversationId: chatHistory.activeConversationId,
                conversations: chatHistory.conversations,
                projectRoot: conversation.projectRoot
            )
            dispatcherIsRouting = false

            if decision.decision == .ask {
                pendingDispatcherChoice = PendingDispatcherChoice(
                    message: text,
                    images: images,
                    decision: decision
                )
                inputText = text
                appendDispatcherArtifact(decision)
                return
            }

            applyDispatcherDecision(decision)
            appendDispatcherArtifact(decision)
            sendResolvedMessage(text: text, images: images)
        }
    }

    func refreshDispatcherSummaryIfNeeded() {
        guard dispatcherMode,
              let activeId = chatHistory.activeConversationId,
              let saved = chatHistory.conversation(id: activeId)
        else {
            return
        }
        let entries = conversation.entries
        let projectRoot = conversation.projectRoot
        let previousSummary = saved.dispatcherSummary ?? ""
        Task {
            guard let summary = await DispatcherRouterService().summarize(
                conversationId: activeId,
                title: saved.title,
                previousSummary: previousSummary,
                entries: entries,
                projectRoot: projectRoot
            ), !summary.isEmpty else {
                return
            }
            await MainActor.run {
                chatHistory.updateDispatcherSummary(id: activeId, summary: summary)
            }
        }
    }

    func resolveDispatcherChoice(
        _ pending: PendingDispatcherChoice,
        as decision: DispatcherDecisionKind
    ) {
        var resolved = pending.decision
        resolved.decision = decision
        if decision == .new {
            resolved.targetSessionId = nil
            resolved.title = resolved.title.isEmpty ? SessionTitleNaming.placeholder : resolved.title
            resolved.reason = "User chose to start fresh after dispatcher uncertainty."
        } else {
            resolved.reason = "User chose to continue after dispatcher uncertainty."
        }
        pendingDispatcherChoice = nil
        inputText = ""
        applyDispatcherDecision(resolved)
        appendDispatcherArtifact(resolved)
        sendResolvedMessage(text: pending.message, images: pending.images)
    }

    func dispatcherQuestion(for decision: DispatcherRoutingDecision) -> String {
        let target = decision.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty {
            return "Continue the current session or start fresh?"
        }
        return "Continue \"\(target)\" or start fresh?"
    }

    private func sendResolvedMessage(
        text: String,
        images: [Data]
    ) {
        if images.isEmpty {
            conversation.sendMessage(text)
        } else {
            conversation.sendMessageWithImages(text, images: images)
        }
    }

    private func applyDispatcherDecision(_ decision: DispatcherRoutingDecision) {
        switch decision.decision {
        case .continue:
            if let target = decision.targetSessionId {
                DispatcherConversationController.restore(
                    conversation: conversation,
                    chatHistory: chatHistory,
                    id: target
                )
            }
        case .new:
            DispatcherConversationController.createNew(
                conversation: conversation,
                chatHistory: chatHistory,
                title: decision.title
            )
        case .delegate:
            break
        case .ask:
            break
        }
    }

    private func appendDispatcherArtifact(_ decision: DispatcherRoutingDecision) {
        let target = decision.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label: String = switch decision.decision {
        case .continue:
            target.isEmpty ? "continued an existing session" : "continued \"\(target)\""
        case .new:
            target.isEmpty ? "started a new session" : "started \"\(target)\""
        case .ask:
            "asked for routing confirmation"
        case .delegate:
            "marked this as delegatable background work"
        }
        let alternatives = decision.alternativesConsidered.isEmpty
            ? ""
            : "\nalternatives_considered: \(decision.alternativesConsidered.prefix(3).joined(separator: ", "))"
        let targetLine = decision.targetSessionId.map { "\ntarget_session_id: \($0.uuidString)" } ?? ""
        var entry = ChatEntry(
            kind: .assistantText,
            text: """
            Dispatcher route: \(label)
            decision: \(decision.decision.rawValue)\(targetLine)
            reason: \(decision.reason)\(alternatives)
            """,
            origin: .system,
            stream: .activity
        )
        entry.isInternalStep = false
        conversation.tree.append(entry: entry, parentId: nil)
        if let id = chatHistory.activeConversationId {
            chatHistory.updateDispatcherDecision(id: id, decision: decision)
        }
    }
}
