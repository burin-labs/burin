//
//  ChatHistoryService+CanonicalSession.swift
//  burin
//
//  Harn canonical session client, timeline hydration, and feedback append.
//

import Foundation
import os
import BurinCore

extension ChatHistoryService {
    private enum CanonicalHistoryAuthority {
        case loading
        case available(HarnCanonicalHistoryBoundaries)
        case unavailable
    }

    struct BindingContext: Sendable {
        let conversationID: UUID
        let projectRoot: String
        let history: ChatHistoryService
    }

    /// For the chat a pane shows. The selection is no answer: windows share it.
    func bindingContext(for chat: UUID?) -> BindingContext? {
        guard let projectRoot, let chat, conversation(id: chat) != nil else { return nil }
        return BindingContext(conversationID: chat, projectRoot: projectRoot, history: self)
    }

    /// A runtime acknowledgement adopts the draft row's canonical session.
    /// The next turn must not depend on a SwiftUI save callback or run-view
    /// export to discover the history the runtime has already committed.
    func bindCanonicalSession(_ sessionID: String, to context: BindingContext) throws {
        guard !sessionID.isEmpty, context.history === self, isFor(context.projectRoot),
              !waitingDeletions.contains(where: { $0.covers(context.conversationID) }),
              let index = conversations.firstIndex(where: { $0.id == context.conversationID }) else {
            throw HarnSessionForkError.unacknowledgedSelection
        }
        let existing = conversations[index].history
        guard existing.source != .harnProjection || existing.harnSessionId == sessionID else {
            throw HarnSessionForkError.unacknowledgedSelection
        }
        conversations[index].history = SavedConversationHistory(
            source: .harnProjection, harnSessionId: sessionID, workspaceRoot: context.projectRoot
        )
        rememberOpenChat()
    }

    /// A missing or unreadable store cannot confirm a deletion.
    func isDeletedFromStore(_ sessionID: String) async -> Bool {
        guard let projectRoot else { return false }
        let store = HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true))
        return await Task.detached(priority: .userInitiated) {
            store.exists && (try? store.hasSession(sessionID)) == false
        }.value
    }

    /// Open a session Harn already forked from `sourceId`'s parent as a new
    /// conversation beside it. `title` names a fork made outside REST.
    func adoptForkedSession(
        sourceId: UUID, parentID: String, childSessionID: String, title: String? = nil
    ) async -> UUID? {
        guard let projectRoot else { return nil }
        do {
            if let title {
                try await write {
                    try await $0.updateCanonicalSession(sessionID: childSessionID, title: title, titlePinned: false)
                }
            }
            let client = try await canonicalSessionClient()
            let snapshot = try await client.fetchCanonicalSessionTimeline(sessionID: childSessionID)
            let history = try await client.fetchCanonicalHistoryBoundaries(sessionID: childSessionID)
            let store = HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true))
            let loader = canonicalSessionLoader
            let child = try await Task.detached(priority: .userInitiated) {
                try loader(store).first { $0.id == childSessionID }
            }.value
            guard let currentIndex = conversations.firstIndex(where: { $0.id == sourceId }),
                  conversations[currentIndex].history.harnSessionId == parentID,
                  let child else { return nil }
            var fork = canonicalConversation(child, projectRoot: projectRoot)
            fork.messages = savedMessages(from: snapshot.nodes, history: history)
            conversations.insert(fork, at: min(currentIndex + 1, conversations.count))
            indexConversation(fork)
            return fork.id
        } catch {
            chatHistoryLogger.error(
                "Could not open forked session \(childSessionID, privacy: .public): \(error.localizedDescription)"
            )
            return nil
        }
    }

    /// The project's session server, started if needed. A project without a
    /// session store has nothing to read or change, so it starts none.
    func canonicalSessionClient() async throws -> ProjectSessionClient {
        guard let projectRoot,
              HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot)).exists else {
            throw ProjectSessionError.transport("This project has no saved sessions.")
        }
        await cleanUp?.makeWay()
        return try await sessionServer(projectRoot)
    }

    /// `sessionID` is the session of the chat being rated, which need not be
    /// the selected one.
    func appendCanonicalFeedback(
        sessionID: String,
        rating: String,
        comment: String,
        modelID: String,
        size: (messages: Int, tokens: Int)
    ) async throws -> Int {
        let conversation = conversations.first { $0.canonicalSessionID == sessionID }
        let comment = CredentialSecretValueRedactor.redactValues(in: comment)
        var payload: [String: ACPValue] = [
            "ts": .string(ISO8601DateFormatter().string(from: Date())),
            "session_id": .string(sessionID),
            "source": .string("ide"),
            "kind": .string(rating),
            "text": .string(comment),
            "model_id": .string(modelID),
            "message_count": .int(size.messages),
            "token_estimate": .int(size.tokens)
        ]
        if let nodeID = conversation?.messages.last(where: {
            $0.canonicalNodeId != nil
        })?.canonicalNodeId {
            payload["node_id"] = .string(nodeID)
        }
        let visibleText = comment.trimmedNonEmpty ?? rating
        let annotationPayload: [String: ACPValue] = [
            "transcript_event": .object([
                "text": .string(visibleText),
                "role": .string("user"),
                "metadata": .object([
                    "annotation_kind": .string("burin.feedback.v1"),
                    "source": .string("ide"),
                    "node_id": payload["node_id"] ?? .null
                ])
            ]),
            "feedback": .object(payload)
        ]
        return try await write {
            try await $0.appendCanonicalSessionEvent(
                sessionID: sessionID,
                customType: "burin.feedback.v1",
                payload: annotationPayload
            )
        }
    }

    func activeCanonicalSessionID() -> String? {
        guard let activeConversationId else { return nil }
        return conversations.first(where: { $0.id == activeConversationId })?
            .history.harnSessionId
    }

    /// Read messages for the chat on screen. Every other chat is read when it
    /// is opened; one without a title is listed under its first message.
    func hydrateCanonicalSessionTimelines() {
        hydrateChats([activeConversationId].compactMap { $0 })
        nameUntitledChats()
    }

    private func nameUntitledChats() {
        guard let projectRoot, conversations.contains(where: {
            $0.canonicalSessionID != nil && SessionTitleNaming.isPlaceholder($0.title)
        }) else { return }
        let store = HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true))
        Task { [weak self] in
            let prompts = await Task.detached(priority: .utility) {
                (try? store.openingPromptsOfUntitledSessions()) ?? [:]
            }.value
            guard let self, !prompts.isEmpty else { return }
            var rows = self.conversations
            for index in rows.indices where SessionTitleNaming.isPlaceholder(rows[index].title) {
                guard let session = rows[index].canonicalSessionID,
                      let title = Self.title(fromPrompt: prompts[session]) else { continue }
                rows[index].title = title
            }
            self.conversations = rows
        }
    }

    private static func title(fromPrompt prompt: String?) -> String? {
        prompt?.trimmedNonEmpty.map { String($0.prefix(80)) }
    }

    /// Read the open chat's messages if they are not here yet.
    func hydrateOpenedChat() {
        guard let id = activeConversationId, unreadChats[id] != nil else { return }
        hydrateChats([id])
    }

    /// A message was sent before the chat's earlier ones arrived. The pane then
    /// holds only the new turn, so it is not saved over the chat, and the whole
    /// chat is read back once the turn ends.
    func noteTurnBeganBeforeMessagesArrived(in id: UUID) -> Bool {
        guard unreadChats[id] != nil else { return false }
        chatsToReadAgain.insert(id)
        return true
    }

    func hydrateChats(_ ids: [UUID]) {
        guard let projectRoot, HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot)).exists else { return }
        var ordered: [UUID] = []
        for id in ids where !hydratingChats.contains(id)
            && conversations.contains(where: { $0.id == id && $0.canonicalSessionID != nil }) {
            hydratingChats.insert(id)
            conversation(id: id)?.canonicalSessionID.map { _ = cleanUp?.openedSessions.insert($0) }
            if unreadChats[id] != nil { unreadChats[id] = .reading }
            ordered.append(id)
        }
        guard !ordered.isEmpty else { return }
        // The chat a project opens with lets the clean-up finish, for a few
        // seconds. Meanwhile its pane says that it is loading. A chat somebody
        // opens does not wait.
        let patience: Duration? = isListing ? .seconds(5) : nil
        Task { @MainActor [weak self] in
            defer { self?.hydratingChats.subtract(ordered) }
            if let patience { await self?.cleanUp?.finish(within: patience) }
            do {
                guard let client = try await self?.canonicalSessionClient() else { return }
                for id in ordered {
                    await self?.hydrateCanonicalSessionTimelines(client: client, projectRoot: projectRoot, only: id)
                    self?.hydratingChats.remove(id)
                }
            } catch {
                guard let self else { return }
                for id in ordered { self.noteReadFailed(id) }
                chatHistoryLogger.error("Could not read saved chats: \(error.localizedDescription)")
            }
        }
    }

    private func noteReadFailed(_ id: UUID) {
        if unreadChats[id] != nil { unreadChats[id] = .failed }
    }

    func hydrateCanonicalSessionTimelines(
        client: ProjectSessionClient, projectRoot: String, only id: UUID? = nil
    ) async {
        guard isFor(projectRoot) else { return }
        let targets = conversations.compactMap { conversation -> (UUID, String)? in
            guard id == nil || conversation.id == id,
                  conversation.history.source == .harnProjection,
                  let sessionID = conversation.history.harnSessionId
            else {
                return nil
            }
            return (conversation.id, sessionID)
        }
        for (conversationID, sessionID) in targets {
            let hydrationID = UUID()
            canonicalTimelineHydrationIDs[conversationID] = hydrationID
            defer {
                if canonicalTimelineHydrationIDs[conversationID] == hydrationID {
                    canonicalTimelineHydrationIDs.removeValue(forKey: conversationID)
                }
            }
            do {
                let snapshot = try await client.fetchCanonicalSessionTimeline(sessionID: sessionID)
                let context = BindingContext(conversationID: conversationID, projectRoot: projectRoot, history: self)
                // Display the fetched transcript before waiting for optional
                // rewind authority. A boundary outage must not hide history.
                guard applyCanonicalTimeline(snapshot, to: context, sessionID: sessionID,
                                             hydrationID: hydrationID, authority: .loading) else { continue }
                do {
                    let history = try await client.fetchCanonicalHistoryBoundaries(sessionID: sessionID)
                    _ = applyCanonicalTimeline(snapshot, to: context, sessionID: sessionID,
                                               hydrationID: hydrationID, authority: .available(history))
                } catch {
                    _ = applyCanonicalTimeline(snapshot, to: context, sessionID: sessionID,
                                               hydrationID: hydrationID, authority: .unavailable)
                    chatHistoryLogger.warning(
                        "Harn rewind metadata unavailable for \(sessionID, privacy: .public): \(error.localizedDescription)"
                    )
                }
            } catch {
                noteReadFailed(conversationID)
                chatHistoryLogger.error(
                    "Failed to load Harn timeline for \(sessionID, privacy: .public): \(error.localizedDescription)"
                )
            }
        }
    }

    private func applyCanonicalTimeline(
        _ snapshot: HarnSessionTimelineSnapshot,
        to context: BindingContext,
        sessionID: String,
        hydrationID: UUID,
        authority: CanonicalHistoryAuthority
    ) -> Bool {
        guard !Task.isCancelled,
              canonicalTimelineHydrationIDs[context.conversationID] == hydrationID,
              let index = conversations.firstIndex(where: { $0.id == context.conversationID }),
              conversations[index].history.harnSessionId == sessionID else { return false }
        let previous = conversations[index].messages
        switch authority {
        case .loading:
            conversations[index].messages = pendingCanonicalMessages(from: snapshot.nodes, previous: previous)
        case .available(let history):
            conversations[index].messages = savedMessages(from: snapshot.nodes, history: history)
        case .unavailable:
            conversations[index].messages = savedMessages(from: snapshot.nodes)
        }
        conversations[index].messages = Self.carryingUnsent(
            Self.carryingDisplayText(conversations[index].messages, from: previous), from: previous
        )
        if SessionTitleNaming.isPlaceholder(conversations[index].title),
           let title = titleFromTimeline(snapshot.nodes) {
            conversations[index].title = title
        }
        if !chatsToReadAgain.contains(context.conversationID) {
            unreadChats.removeValue(forKey: context.conversationID)
        }
        indexConversation(conversations[index])
        canonicalTimelineHydrations.send(context)
        return true
    }

    /// Harn's timeline holds the full prompt of a host-composed turn but not the
    /// action label the bubble shows, so a rebuilt row takes the label of a
    /// cached row with the same prompt. Each label is used once, in order.
    static func carryingDisplayText(_ messages: [SavedMessage], from previous: [SavedMessage]) -> [SavedMessage] {
        var labels: [String: [String]] = [:]
        for message in previous where message.kind == "user" {
            if let label = message.displayText { labels[message.text, default: []].append(label) }
        }
        guard !labels.isEmpty else { return messages }
        return messages.map { message in
            guard message.kind == "user", message.displayText == nil,
                  let label = labels[message.text]?.first else { return message }
            labels[message.text]?.removeFirst()
            var labeled = message
            labeled.displayText = label
            return labeled
        }
    }

    /// A message whose turn was refused is in no store, so reading the chat
    /// again must not drop it.
    static func carryingUnsent(_ messages: [SavedMessage], from previous: [SavedMessage]) -> [SavedMessage] {
        let stored = Set(messages.map(\.id))
        return previous.filter { $0.isUnsent && !stored.contains($0.id) }.reduce(into: messages) { messages, unsent in
            let index = messages.firstIndex { $0.timestamp > unsent.timestamp } ?? messages.endIndex
            messages.insert(unsent, at: index)
        }
    }

    private func pendingCanonicalMessages(
        from nodes: [HarnSessionTimelineNode], previous: [SavedMessage]
    ) -> [SavedMessage] {
        let priorMessages = previous.reduce(into: [UUID: SavedMessage]()) { $0[$1.id] = $1 }
        let sources = nodes.reduce(into: [String: String]()) { sources, node in
            sources[node.id] = node.links.first(where: { $0.kind == "source_event" })?.targetId
        }
        var messages = savedMessages(from: nodes)
        for index in messages.indices {
            let message = messages[index]
            guard message.kind == "user", let nodeID = message.canonicalNodeId,
                  let previous = priorMessages[message.id], previous.canonicalNodeId == nodeID,
                  previous.text == message.text, previous.callerMessageId == message.callerMessageId,
                  let anchor = previous.historyAnchor, sources[nodeID] == anchor.sourceEventId else { continue }
            // A pending request says nothing new about authority. Reuse only
            // the same acknowledged source.
            messages[index].historyAnchor = anchor
        }
        return messages
    }

    func savedMessages(
        from nodes: [HarnSessionTimelineNode],
        history: HarnCanonicalHistoryBoundaries? = nil
    ) -> [SavedMessage] {
        let anchors = canonicalHistoryAnchors(history)
        return nodes.sorted { $0.order < $1.order }.compactMap { node in
            let attributes = node.attributes.objectValue ?? [:]
            let occurredAt = Date(
                timeIntervalSince1970: Double(node.occurredAtMs ?? 0) / 1_000
            )
            let startedAt = node.startMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) } ?? occurredAt
            let role = attributes["role"]?.stringValue
            if node.category == "tool" {
                let input = Self.compactHarnACPValue(attributes["input"])
                let output = Self.compactHarnACPValue(attributes["output"])
                let isError = attributes["isError"]?.boolValue == true
                    || node.status == "failed"
                return SavedMessage(
                    id: canonicalStableUUID(for: node.id),
                    kind: "tool",
                    text: node.name,
                    origin: "harn",
                    stream: "activity",
                    toolName: node.name,
                    toolInput: input,
                    toolInputJson: input,
                    toolResult: output,
                    toolEndedAt: occurredAt,
                    isToolError: isError,
                    timestamp: startedAt,
                    canonicalNodeId: node.id,
                    canonicalParentId: node.parentId,
                    canonicalStatus: node.status,
                    canonicalReferenceIds: node.references.compactMap(\.id),
                    canonicalLinkTargets: node.links.compactMap(\.targetId)
                )
            }
            let kind: String
            let origin: String
            let stream: String
            switch (node.category, role) {
            case ("message", "user"):
                kind = "user"
                origin = "ide_user"
                stream = "conversation"
            case ("message", "assistant"):
                kind = "assistant"
                origin = "agent"
                stream = "conversation"
            case ("plan", _):
                kind = "planner_plan"
                origin = "harn"
                stream = "conversation"
            default:
                // Unknown Harn semantic nodes stay inspectable in debug.
                kind = "thinking"
                origin = "harn"
                stream = "internal_debug"
            }
            let historyAnchor = canonicalHistoryAnchor(for: node, anchors: anchors)
            let callerMessageId = canonicalCallerMessageID(for: node)
            return SavedMessage(
                id: canonicalStableUUID(for: node.id),
                kind: kind,
                text: node.name,
                origin: origin,
                stream: stream,
                isToolError: false,
                timestamp: occurredAt,
                canonicalNodeId: node.id,
                canonicalParentId: node.parentId,
                canonicalStatus: node.status,
                canonicalReferenceIds: node.references.compactMap(\.id),
                canonicalLinkTargets: node.links.compactMap(\.targetId),
                historyAnchor: historyAnchor,
                callerMessageId: callerMessageId,
                userTurnContent: role == "user"
                    ? attributes["raw_message"]?["content"].flatMap(UserTurnContent.init(canonicalContent:))
                    : nil
            )
        }
    }

    private func canonicalHistoryAnchors(_ history: HarnCanonicalHistoryBoundaries?) -> [String: HarnHistoryAnchor] {
        Dictionary(grouping: history?.positions ?? [], by: \.sourceEventId).compactMapValues { positions in
            guard positions.count == 1, let position = positions.first else { return nil }
            return HarnHistoryAnchor(sessionId: position.originSessionId, sourceEventId: position.sourceEventId)
        }
    }

    private func canonicalHistoryAnchor(
        for node: HarnSessionTimelineNode, anchors: [String: HarnHistoryAnchor]
    ) -> HarnHistoryAnchor? {
        guard node.category == "message",
              let source = node.links.first(where: { $0.kind == "source_event" })?.targetId else { return nil }
        // Timeline references locate this branch's copied record. Harn's typed
        // boundaries preserve the original acknowledgement through every fork.
        return anchors[source]
    }

    // Preserve correlation across reload/fork without treating a caller's
    // arbitrary identifier as a unique native row or checkpoint authority.
    private func canonicalCallerMessageID(for node: HarnSessionTimelineNode) -> String? {
        guard node.category == "message",
              node.attributes.objectValue?["role"]?.stringValue == "user",
              let callerID = node.links.first(where: { $0.kind == "message" })?.targetId else {
            return nil
        }
        return callerID
    }

    func titleFromTimeline(
        _ nodes: [HarnSessionTimelineNode]
    ) -> String? {
        nodes.first {
            $0.category == "message"
                && $0.attributes.objectValue?["role"]?.stringValue == "user"
        }.flatMap { Self.title(fromPrompt: $0.name) }
    }

    static func compactHarnACPValue(_ value: HarnACPValue?) -> String? {
        guard let value else { return nil }
        if let string = value.stringValue {
            return string.trimmedNonEmpty
        }
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)?.trimmedNonEmpty
    }
}
