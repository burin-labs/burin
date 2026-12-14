//
//  ConversationManager+Handoff.swift
//  BurinApp
//

import Foundation
import BurinCore

extension ConversationManager {
    func seedHandoff(_ envelope: HandoffEnvelope) {
        clearConversation()

        let message = envelope.seedMessage()
        pendingHandoffReminders = [envelope.reminderSpec()]

        var entry = ChatEntry(kind: .userMessage, text: message)
        entry.origin = .system
        entry.stream = .conversation
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
        messageHistory.append(["role": "user", "content": message])

        transcriptStore.apply(.upsertReminder(envelope.reminderEntry()))
        transcriptStore.apply(.appendHandoffEvent(envelope.handoffEventEntry()))
    }
}
