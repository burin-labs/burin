import BurinCore
import Foundation

private let savedMessageLog = BurinLogger(subsystem: "com.burin.code", category: "SavedMessage")

extension ConversationManager {
    /// Save an admitted message before the workspace scan and model checks.
    /// A branch or persona gets its session from the turn itself.
    func saveBeforeTurn(_ entry: ChatEntry) async -> Bool {
        guard entry.origin == .ideUser, let content = entry.userTurnContent,
              pendingSideChatFork == nil, pendingPersonaInvocation == nil else { return false }
        let root = projectRoot
        let draft = draftConversationID
        let session = representedSessionID
        let context = chatHistory.isFor(root) ? chatHistory.bindingContext(for: savedChatID) : nil
        await ProjectServices.existing(at: root)?.chatHistory.cleanUp?.makeWay()
        guard !Task.isCancelled, !isBeingDeleted, root == projectRoot, draft == draftConversationID else {
            return false
        }
        let messageID = entry.id.uuidString
        do {
            let saved = try await HarnSavedMessage.save(
                content, messageID: messageID, sessionID: session, projectRoot: root, environment: [:]
            )
            // Stop can arrive while the store writes. Keep its receipt with the
            // original chat, even when the turn will never start.
            if root == projectRoot, draft == draftConversationID, tree.nodes[entry.id] != nil,
               representedSessionID == session || representedSessionID == saved.sessionId {
                representedSessionID = saved.sessionId
                tree.updateEntry(id: entry.id) { $0.callerMessageId = messageID }
            }
            if let context {
                do {
                    try context.history.bindCanonicalSession(saved.sessionId, to: context)
                } catch {
                    savedMessageLog.error("The message is saved but the chat list could not update: \(error.localizedDescription)")
                }
            }
            return true
        } catch {
            savedMessageLog.error("Could not save the message before its turn: \(error.localizedDescription)")
            return false
        }
    }

    func isUnanswered(_ entry: ChatEntry) -> Bool {
        entry.kind == .userMessage && entry.callerMessageId != nil && !entry.isUnsent
            && !isProcessing && activeVMBridge == nil && tree.unansweredMessageID() == entry.id
    }

    func missingReply(to entry: ChatEntry) -> String? {
        if entry.isUnsent { return L10n.Chat.notSent }
        return isUnanswered(entry) ? L10n.Chat.noAnswer : nil
    }
}
