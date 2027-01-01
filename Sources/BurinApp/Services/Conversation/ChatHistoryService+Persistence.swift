//
//  ChatHistoryService+Persistence.swift
//  burin
//
//  Canonical session loading and run-record history projection.
//

import Foundation
import os
import BurinCore

extension SavedConversation {
    /// The Harn session that holds this chat, once the runtime has one.
    var canonicalSessionID: String? {
        history.source == .harnProjection ? history.harnSessionId : nil
    }
}

extension ChatHistoryService {

    // MARK: - Persistence

    func initialHistory(conversationId: UUID) -> SavedConversationHistory {
        guard let projectRoot = projectRoot?.trimmedNonEmpty else { return .legacyLocal() }
        return SavedConversationHistory(
            source: .localCache,
            harnSessionId: conversationId.uuidString,
            workspaceRoot: projectRoot
        )
    }

    func resolvedRunRecordPath(override: String?, existing: String?) -> String? {
        guard let override else { return existing?.trimmedNonEmpty }
        return override.trimmedNonEmpty
    }

    func updateHistoryAfterRunRecordChange(at index: Int, runRecordPath: String?) {
        // Runtime acknowledgement and the canonical store own session identity.
        // A missing diagnostic run view cannot turn that session into a draft.
        guard conversations[index].history.source != .harnProjection else { return }
        if runRecordPath == nil {
            conversations[index].history = initialHistory(conversationId: conversations[index].id)
            return
        }
        conversations[index].history = historyForPersistence(
            existing: conversations[index].history,
            runRecordPath: runRecordPath,
            conversationId: conversations[index].id
        )
    }

    func historyForPersistence(
        existing: SavedConversationHistory,
        runRecordPath: String?,
        conversationId: UUID
    ) -> SavedConversationHistory {
        guard let projectRoot else { return existing }
        guard let runRecordPath = runRecordPath?.trimmedNonEmpty,
              let signature = HarnSessionInspector.historySignatureFromRunView(
                path: runRecordPath,
                projectRoot: projectRoot
              )
        else {
            return existing
        }

        let source: SavedConversationHistorySource = signature.hasProjectionSignature
            ? .harnProjection
            : .localCache
        return SavedConversationHistory(
            source: source,
            harnSessionId: signature.sessionId
                ?? existing.harnSessionId
                ?? conversationId.uuidString,
            workspaceRoot: projectRoot,
            lastHarnEventId: signature.lastEventId ?? existing.lastHarnEventId,
            projectionId: signature.projectionId ?? existing.projectionId,
            projectionHash: signature.projectionHash ?? existing.projectionHash,
            projectionPrefixHash: signature.projectionPrefixHash ?? existing.projectionPrefixHash
        )
    }

    /// Project the canonical Harn session store into the history list.
    ///
    /// The query is synchronous SQLite over up to 500 sessions against a file
    /// another process may be writing, so it runs off the main actor rather
    /// than freezing the window for the length of a project open (bc#6610).
    ///
    /// A reload adds and refreshes chats. It never drops a chat the store has
    /// not heard of, renames the row of one already listed, or moves the
    /// selection off a chat that still exists: the pane shows the selection.
    ///
    /// The first answer starts the clean-up too. Returns false when the store
    /// could not be read.
    @discardableResult
    func loadConversations(isFirst: Bool = false) async -> Bool {
        guard let projectRoot else { return true }
        historyReloads &+= 1
        let reload = historyReloads
        // Only a session listed before the query can be missing because it was
        // deleted. One adopted while the query ran is newer than the answer.
        let sessionsBefore = Set(conversations.compactMap(\.canonicalSessionID))
        let store = HarnCanonicalSessionStore(
            projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true)
        )
        let sessions: [HarnCanonicalSession]
        let canonicalSessionLoader = self.canonicalSessionLoader
        do {
            sessions = try await Task.detached(priority: .userInitiated) {
                try canonicalSessionLoader(store)
            }.value
        } catch {
            guard !Task.isCancelled, reload == historyReloads else { return true }
            // Keep this project's chats; a failed read says nothing about them.
            replaceConversations(conversations)
            // The assistant pane says so when the chats were never listed.
            if !isFirst {
                NotificationManager.shared.addNotification(.warning(
                    String(localized: "Could not refresh your chats"),
                    detail: String(localized: "Some chats may be missing or out of date. The chat you have open is not affected.")
                ))
            }
            chatHistoryLogger.error(
                "Failed to project Harn session history \(store.databaseURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)"
            )
            return false
        }
        // A newer reload may have started, and it knows about deletions this
        // answer predates.
        guard !Task.isCancelled, reload == historyReloads else { return true }
        let current = conversations
        let known = current.reduce(into: [String: SavedConversation]()) { rows, row in
            guard let sessionID = row.canonicalSessionID else { return }
            if rows[sessionID] == nil || row.id == activeConversationId { rows[sessionID] = row }
        }
        var unread = unreadChats
        let listed = sessions.map { session in
            // A chat started here keeps the id it was created with, so adopting
            // its session does not read as a switch to another chat.
            let saved = known[session.id]
            var conversation = canonicalConversation(session, projectRoot: projectRoot, id: saved?.id)
            conversation.messages = saved?.messages ?? []
            // The store has no title yet, but this row already shows a name.
            if let shown = saved?.title, SessionTitleNaming.isPlaceholder(conversation.title) { conversation.title = shown }
            if saved == nil { unread[conversation.id] = .reading }
            return conversation
        }
        let listedSessions = Set(sessions.map(\.id))
        let unlisted = current.compactMap { row -> SavedConversation? in
            guard let sessionID = row.canonicalSessionID else { return row }
            guard !listedSessions.contains(sessionID) else { return nil }
            return sessionsBefore.contains(sessionID) ? keepingUnsent(of: row) : row
        }
        unreadChats = unread
        // Before the messages are read: once a session server is up, the store is
        // in use and the clean-up would be refused.
        if isFirst {
            cleanUp?.start { [weak self] in await self?.loadConversations() }
        }
        isListing = true
        defer { isListing = false }
        replaceConversations(unlisted + listed)
        hydrateCanonicalSessionTimelines()
        return true
    }

    /// What stays of a chat deleted elsewhere: the message that was not sent, in
    /// a chat without a session, so sending it again starts a new one.
    private func keepingUnsent(of row: SavedConversation) -> SavedConversation? {
        let unsent = row.messages.filter(\.isUnsent)
        guard !unsent.isEmpty, !waitingDeletions.contains(where: { $0.chatID == row.id || $0.chatID == nil }) else { return nil }
        var kept = row
        kept.messages = unsent
        kept.history = initialHistory(conversationId: row.id)
        return kept
    }

    private func replaceConversations(_ rows: [SavedConversation]) {
        conversations = rows
        if !rows.contains(where: { $0.id == activeConversationId }) {
            let lastOpen = lastOpenSession()
            activeConversationId = (rows.first { $0.canonicalSessionID != nil && $0.canonicalSessionID == lastOpen } ?? rows.first)?.id
        }
    }

    private static let lastOpenSessionsKey = "burin_lastOpenChatSessions"

    /// The chat a relaunch opens: the one last on screen in this project.
    private func lastOpenSession() -> String? {
        projectRoot.flatMap {
            (defaults.dictionary(forKey: Self.lastOpenSessionsKey) as? [String: String])?[ProjectServices.key($0)]
        }
    }

    func rememberOpenChat() {
        guard let projectRoot, let session = activeCanonicalSessionID() else { return }
        cleanUp?.openedSessions.insert(session)
        guard session != lastOpenSession() else { return }
        var sessions = defaults.dictionary(forKey: Self.lastOpenSessionsKey) as? [String: String] ?? [:]
        sessions[ProjectServices.key(projectRoot)] = session
        defaults.set(sessions, forKey: Self.lastOpenSessionsKey)
    }

    /// Reload and fork project the same canonical facts. Diagnostic run views
    /// and cached worker state from a discarded turn cannot define a child.
    func canonicalConversation(
        _ session: HarnCanonicalSession, projectRoot: String, id: UUID? = nil
    ) -> SavedConversation {
        SavedConversation(
            id: id ?? session.stableUUID,
            title: session.title?.trimmedNonEmpty ?? SessionTitleNaming.placeholder,
            messages: [],
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            tokenCount: Int(clamping: session.inputTokens + session.outputTokens),
            parentSessionId: session.parentSessionID,
            sessionType: session.sessionType,
            model: session.model,
            costUSDMicros: session.costUSDMicros,
            history: SavedConversationHistory(
                source: .harnProjection,
                harnSessionId: session.id,
                workspaceRoot: projectRoot,
                lastHarnEventId: session.lastEventID.map(String.init)
            )
        )
    }

    func indexConversation(_ conv: SavedConversation) {
        SpotlightIndexingService.shared.indexConversation(conv, projectRoot: projectRoot)
    }
}
