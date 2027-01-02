import Foundation
import BurinHostCoreBindings

/// A sent message that is in the chat's history before its turn is prepared.
public enum HarnSavedMessage {
    /// Save `content` under `messageID` and return its place in the history.
    /// Without a `sessionID` the chat is new, and the anchor names the one made
    /// for it. The turn has to open that chat and send the same message id.
    public static func save(
        _ content: UserTurnContent, messageID: String, sessionID: String?,
        projectRoot: String, environment: [String: String]
    ) async throws -> HarnHistoryAnchor {
        let chat = sessionID ?? UUID().uuidString.lowercased()
        // Encoding attachments and writing the store can both take time.
        let source = try await Task.detached(priority: .userInitiated) {
            let blocks = try String(decoding: JSONEncoder().encode(content.blocks), as: UTF8.self)
            let roots = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot, baseEnvironment: environment)
            return try saveMessageBeforeTurn(
                projectRoot: HarnVMBridge.agentWorkspaceRoot(projectRoot: projectRoot, environment: roots),
                stateRoot: roots["HARN_STATE_DIR"] ?? "", sessionId: chat, isNew: sessionID == nil,
                messageId: messageID, content: blocks
            )
        }.value
        return HarnHistoryAnchor(sessionId: chat, sourceEventId: source)
    }
}
