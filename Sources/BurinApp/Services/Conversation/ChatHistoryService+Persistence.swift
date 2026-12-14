//
//  ChatHistoryService+Persistence.swift
//  burin
//
//  Canonical session loading and run-record history projection.
//

import Foundation
import os
import BurinCore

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
    func loadConversations() async {
        guard let projectRoot else { return }
        let selectedSessionID = activeCanonicalSessionID()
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
            guard !Task.isCancelled, self.projectRoot == projectRoot else { return }
            conversations = []
            activeConversationId = nil
            chatHistoryLogger.error(
                "Failed to project Harn session history \(store.databaseURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)"
            )
            return
        }
        // The user may have opened another project while the query ran; those
        // sessions belong to a workspace this service no longer represents.
        guard !Task.isCancelled, self.projectRoot == projectRoot else { return }
        let previous = conversations.reduce(into: [UUID: SavedConversation]()) { $0[$1.id] = $1 }
        conversations = sessions.map { session in
            var conversation = canonicalConversation(session, projectRoot: projectRoot)
            if let saved = previous[conversation.id], saved.history.source == .harnProjection,
               saved.history.harnSessionId == session.id, saved.history.workspaceRoot == projectRoot {
                conversation.messages = saved.messages
            }
            return conversation
        }
        if !conversations.contains(where: { $0.id == activeConversationId }) {
            activeConversationId = conversations.first(where: {
                $0.history.harnSessionId == selectedSessionID
            })?.id ?? conversations.first?.id
        }
        hydrateCanonicalSessionTimelines()
    }

    /// Reload and fork project the same canonical facts. Diagnostic run views
    /// and cached worker state from a discarded turn cannot define a child.
    func canonicalConversation(_ session: HarnCanonicalSession, projectRoot: String) -> SavedConversation {
        SavedConversation(
            id: session.stableUUID,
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
