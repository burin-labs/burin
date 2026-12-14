//
//  BackgroundCompletionNotificationRoute.swift
//  BurinApp
//
//  Resolve the completion toast to the exact recorded agent run. A registry
//  UUID is not a canonical Harn session ID, so never use it as a conversation
//  identity or fall through to the unrelated workflow inbox.
//

import Foundation
import BurinCore

enum BackgroundCompletionNotificationRoute {
    static func conversationID(
        for sessionID: String,
        projectRoot: String,
        in conversations: [SavedConversation]
    ) -> UUID? {
        conversations.first(where: {
            $0.history.harnSessionId == sessionID
                && $0.history.workspaceRoot == projectRoot
        })?.id
    }

    static func action(
        userInfo: [String: String],
        entries: [HarnSessionEntry],
        sessionIDFromRunRecord: (String, String) -> String?
    ) -> SystemIntegrationAction? {
        guard let rawID = userInfo["session_id"],
              userInfo["workflow_notification_id"] == rawID,
              let registryID = UUID(uuidString: rawID),
              let entry = entries.first(where: { $0.id == registryID }),
              entry.kind == .agentLoop,
              userInfo["project_root"] == entry.projectRoot,
              let runRecordPath = entry.runRecordPath,
              let canonicalID = sessionIDFromRunRecord(runRecordPath, entry.projectRoot),
              !canonicalID.isEmpty else {
            return nil
        }
        return .openCanonicalSession(id: canonicalID, projectPath: entry.projectRoot)
    }
}
