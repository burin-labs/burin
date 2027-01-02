//
//  ChatHistoryService.swift
//  burin
//
//  Projects Harn's canonical session store into the native chat UI. Harn owns
//  durable session metadata and chronology; this service keeps only live UI
//  state between canonical reloads.
//

import Foundation
import Combine
import os
import BurinCore

// Shared across ChatHistoryService+*.swift extensions in this module.
let chatHistoryLogger = Logger(subsystem: "com.burin.code", category: "ChatHistory")

private func chatEntryKindString(_ kind: ChatEntryKind) -> String {
    switch kind {
    case .userMessage: return "user"
    case .assistantText: return "assistant"
    case .plannerQuestion: return "planner_question"
    case .plannerPlan: return "planner_plan"
    case .toolCall: return "tool"
    case .thinkingStep: return "thinking"
    case .subAgentActivity: return "subagent"
    case .explorationResult: return "exploration"
    case .pipelinePhase: return "pipeline_phase"
    case .artifact: return "artifact"
    }
}

enum SavedConversationHistorySource: String, Codable {
    case harnProjection = "harn_projection"
    case localCache = "local_cache"
    case legacyLocal = "legacy_local"
}

struct SavedConversationHistory: Codable, Equatable {
    static let currentCacheSchemaVersion = 1

    var source: SavedConversationHistorySource
    var harnSessionId: String?
    var workspaceRoot: String?
    var lastHarnEventId: String?
    var projectionId: String?
    var projectionHash: String?
    var projectionPrefixHash: String?
    var cacheSchemaVersion: Int

    init(
        source: SavedConversationHistorySource,
        harnSessionId: String? = nil,
        workspaceRoot: String? = nil,
        lastHarnEventId: String? = nil,
        projectionId: String? = nil,
        projectionHash: String? = nil,
        projectionPrefixHash: String? = nil,
        cacheSchemaVersion: Int = SavedConversationHistory.currentCacheSchemaVersion
    ) {
        self.source = source
        self.harnSessionId = harnSessionId?.trimmedNonEmpty
        self.workspaceRoot = workspaceRoot?.trimmedNonEmpty
        self.lastHarnEventId = lastHarnEventId?.trimmedNonEmpty
        self.projectionId = projectionId?.trimmedNonEmpty
        self.projectionHash = projectionHash?.trimmedNonEmpty
        self.projectionPrefixHash = projectionPrefixHash?.trimmedNonEmpty
        self.cacheSchemaVersion = cacheSchemaVersion
    }

    static func legacyLocal() -> SavedConversationHistory {
        SavedConversationHistory(source: .legacyLocal, cacheSchemaVersion: 0)
    }

    var hasProjectionSignature: Bool {
        projectionId != nil || projectionHash != nil || projectionPrefixHash != nil
    }

    var displayLabel: String {
        switch source {
        case .harnProjection:
            return "Harn projection"
        case .localCache:
            return hasProjectionSignature ? "Harn cache" : "Local snapshot"
        case .legacyLocal:
            return "Legacy local"
        }
    }
}

struct SavedConversation: Codable, Identifiable {
    let id: UUID
    var title: String
    var messages: [SavedMessage]
    var createdAt: Date
    var updatedAt: Date
    var tokenCount: Int
    /// Most recent persisted Harn run record path for this conversation.
    var lastRunRecordPath: String?
    /// Compact dispatcher-facing summary. The router consumes this instead
    /// of full transcripts so persistent one-chat routing stays cheap.
    var dispatcherSummary: String?
    var dispatcherSummaryUpdatedAt: Date?
    var dispatcherLastDecision: SavedDispatcherDecision?
    /// Non-terminal child agents the parent still owns at the last
    /// persisted checkpoint. Restore uses these handles to reconcile the
    /// saved view of the child set with the runtime's current worker set.
    var children: [SubagentHandle]?
    /// Harn-owned lineage and session classification.
    var parentSessionId: String?
    var sessionType: String?
    /// Harn-owned model and aggregate cost metadata.
    var model: String?
    var costUSDMicros: UInt64
    /// Provenance for this in-memory product projection. Harn is the durable
    /// source for attached sessions; locally created rows exist only until the
    /// canonical runtime begins journaling the session.
    var history: SavedConversationHistory

    init(
        id: UUID = UUID(),
        title: String = SessionTitleNaming.placeholder,
        messages: [SavedMessage] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        tokenCount: Int = 0,
        lastRunRecordPath: String? = nil,
        dispatcherSummary: String? = nil,
        dispatcherSummaryUpdatedAt: Date? = nil,
        dispatcherLastDecision: SavedDispatcherDecision? = nil,
        children: [SubagentHandle]? = nil,
        parentSessionId: String? = nil,
        sessionType: String? = nil,
        model: String? = nil,
        costUSDMicros: UInt64 = 0,
        history: SavedConversationHistory = .legacyLocal()
    ) {
        self.id = id
        self.title = title
        self.messages = messages
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.tokenCount = tokenCount
        self.lastRunRecordPath = lastRunRecordPath
        self.dispatcherSummary = dispatcherSummary
        self.dispatcherSummaryUpdatedAt = dispatcherSummaryUpdatedAt
        self.dispatcherLastDecision = dispatcherLastDecision
        self.children = children
        self.parentSessionId = parentSessionId
        self.sessionType = sessionType
        self.model = model
        self.costUSDMicros = costUSDMicros
        self.history = history
    }

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case messages
        case createdAt
        case updatedAt
        case tokenCount
        case lastRunRecordPath
        case dispatcherSummary
        case dispatcherSummaryUpdatedAt
        case dispatcherLastDecision
        case children
        case parentSessionId
        case sessionType
        case model
        case costUSDMicros
        case history
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        messages = try container.decodeIfPresent([SavedMessage].self, forKey: .messages) ?? []
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        tokenCount = try container.decodeIfPresent(Int.self, forKey: .tokenCount) ?? 0
        lastRunRecordPath = try container.decodeIfPresent(String.self, forKey: .lastRunRecordPath)
        dispatcherSummary = try container.decodeIfPresent(String.self, forKey: .dispatcherSummary)
        dispatcherSummaryUpdatedAt = try container.decodeIfPresent(
            Date.self,
            forKey: .dispatcherSummaryUpdatedAt
        )
        dispatcherLastDecision = try container.decodeIfPresent(
            SavedDispatcherDecision.self,
            forKey: .dispatcherLastDecision
        )
        children = try container.decodeIfPresent([SubagentHandle].self, forKey: .children)
        parentSessionId = try container.decodeIfPresent(String.self, forKey: .parentSessionId)
        sessionType = try container.decodeIfPresent(String.self, forKey: .sessionType)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        costUSDMicros = try container.decodeIfPresent(UInt64.self, forKey: .costUSDMicros) ?? 0
        history = try container.decodeIfPresent(
            SavedConversationHistory.self,
            forKey: .history
        ) ?? .legacyLocal()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(messages, forKey: .messages)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(tokenCount, forKey: .tokenCount)
        try container.encodeIfPresent(lastRunRecordPath, forKey: .lastRunRecordPath)
        try container.encodeIfPresent(dispatcherSummary, forKey: .dispatcherSummary)
        try container.encodeIfPresent(
            dispatcherSummaryUpdatedAt,
            forKey: .dispatcherSummaryUpdatedAt
        )
        try container.encodeIfPresent(dispatcherLastDecision, forKey: .dispatcherLastDecision)
        try container.encodeIfPresent(children, forKey: .children)
        try container.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try container.encodeIfPresent(sessionType, forKey: .sessionType)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encode(costUSDMicros, forKey: .costUSDMicros)
        try container.encode(history, forKey: .history)
    }
}

/// One non-closed subagent that the parent session is responsible for
/// re-attaching to on restore (#943). Mirrors the JSON envelope the
/// issue specifies — `handle`, `child_session_id`, `status`, `summary`.
/// Codable fields use the snake-case wire keys so this struct round-trips
/// cleanly through Harn's transcript / checkpoint payloads.
struct SubagentHandle: Codable, Equatable, Identifiable {
    /// Stable per-process identifier the parent uses to address this
    /// child (`__host_worker_pause(handle)`, `__host_worker_resume(handle)`).
    let handle: String
    /// ACP session id of the child. May be `nil` for very short-lived
    /// children that completed before getting a session, but is required
    /// for any child the operator will need to re-attach to.
    var childSessionId: String?
    /// Current status at capture time. Constrained to the Harn-emitted
    /// vocabulary so renderers don't have to be defensive about typos —
    /// see `__host_worker_list()` result shape.
    var status: SubagentHandleStatus
    /// Short single-line description suitable for a sidebar / list row.
    /// Concatenated by the writer; readers can split if they need parts.
    var summary: String

    /// `Identifiable` so SwiftUI lists can use the handle as a stable id
    /// across reconnect events.
    var id: String { handle }

    enum CodingKeys: String, SnakeCaseCodingKey { case handle, childSessionId, status, summary }
}

/// The vocabulary Harn uses for `WorkerState.status` strings. Captured
/// as a typed enum so renderers don't carry literal `"running"` /
/// `"suspended"` strings around — keeps the call sites self-documenting
/// and prevents typos. Unknown values decode as `.unknown(raw)`.
enum SubagentHandleStatus: Equatable, Codable {
    case running
    case progressed
    case suspended
    case completed
    case failed
    case stopped
    case cancelled
    case awaiting
    case awaitingInput
    /// Catch-all for any Harn-side status string that doesn't match the
    /// known set. Lets us keep working in mixed-version environments
    /// where harn-vm may add new statuses ahead of burin-code surfacing
    /// them. Decoders preserve the raw string verbatim.
    case unknown(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = SubagentHandleStatus(rawValue: raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    init(rawValue: String) {
        switch rawValue.lowercased() {
        case "running": self = .running
        case "progressed": self = .progressed
        case "suspended": self = .suspended
        case "completed": self = .completed
        case "failed": self = .failed
        case "stopped": self = .stopped
        case "cancelled", "canceled": self = .cancelled
        case "awaiting": self = .awaiting
        case "awaiting_input", "awaitinginput": self = .awaitingInput
        default: self = .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .running: return "running"
        case .progressed: return "progressed"
        case .suspended: return "suspended"
        case .completed: return "completed"
        case .failed: return "failed"
        case .stopped: return "stopped"
        case .cancelled: return "cancelled"
        case .awaiting: return "awaiting"
        case .awaitingInput: return "awaiting_input"
        case .unknown(let raw): return raw
        }
    }

    var isClosed: Bool {
        switch self {
        case .completed, .failed, .stopped, .cancelled:
            return true
        case .running, .progressed, .suspended, .awaiting, .awaitingInput, .unknown:
            return false
        }
    }
}

struct SavedDispatcherDecision: Codable, Equatable {
    var decision: String
    var targetSessionId: UUID?
    var reason: String
    var alternativesConsidered: [String]

    init(_ decision: DispatcherRoutingDecision) {
        self.decision = decision.decision.rawValue
        self.targetSessionId = decision.targetSessionId
        self.reason = decision.reason
        self.alternativesConsidered = decision.alternativesConsidered
    }
}

@MainActor
final class ChatHistoryService: ObservableObject {
    typealias CanonicalSessionLoader = @Sendable (HarnCanonicalSessionStore) throws -> [HarnCanonicalSession]

    /// Replaceable so a test can hold or fail one read of the shared history.
    var canonicalSessionLoader: CanonicalSessionLoader
    /// Nil without a project.
    let cleanUp: ChatCleanUp?

    @Published var conversations: [SavedConversation] = []
    /// Every switch, from any entry point, bumps `activeConversationChanges`;
    /// long-running work bound to one conversation checks it at each await.
    @Published var activeConversationId: UUID? {
        didSet {
            guard oldValue != activeConversationId else { return }
            activeConversationChanges &+= 1
            if !isListing { cleanUp?.end() }
            rememberOpenChat()
            hydrateOpenedChat()
        }
    }
    private(set) var activeConversationChanges = 0
    /// Counts reloads, so an answer from before the latest one is dropped.
    var historyReloads = 0
    let canonicalTimelineHydrations = PassthroughSubject<BindingContext, Never>()
    var canonicalTimelineHydrationIDs: [UUID: UUID] = [:]
    /// A deletion on its way, for every pane and window of the project.
    @MainActor
    final class Deletion {
        /// Nil for every chat of the project.
        let chatID: UUID?
        let sessionID: String?
        let stage: DeletionStage
        /// Turns that panes stopped for it. They may write until they have ended.
        var stoppedTurns: [Task<Void, Never>] = []
        /// Goal commands that Harn has not finished yet.
        var goalWrites: [Task<Void, Never>] = []

        init(chatID: UUID?, sessionID: String?, stage: DeletionStage) {
            self.chatID = chatID
            self.sessionID = sessionID
            self.stage = stage
        }

        func covers(_ chat: UUID) -> Bool { chatID == nil || chatID == chat }
    }
    enum DeletionStage: Equatable { case started, finished(wasOpen: Bool) }
    let deletions = PassthroughSubject<Deletion, Never>()
    /// Deletions the store has not answered yet. Anything written to one of their
    /// chats would bring it back.
    @Published private(set) var waitingDeletions: [Deletion] = []
    enum UnreadState { case reading, failed }

    /// Chats with stored messages that are not in `conversations` yet. They
    /// must never look empty, and nothing may be saved over them.
    @Published var unreadChats: [UUID: UnreadState] = [:]
    var chatsToReadAgain: Set<UUID> = []
    /// Chats with a read under way.
    var hydratingChats: Set<UUID> = []
    var defaults: UserDefaults = .standard
    /// Replaceable so a test can make the session server fail to start.
    var sessionServer: @MainActor (String) async throws -> LocalAgentServerClient = CompanionWorkspaces.canonicalClient
    /// A change the person asked for that the store did not take.
    @Published var failedChange: FailedChange?
    /// Set when a resumable recent conversation is detected on project open
    @Published var resumableConversationId: UUID?

    /// The project these chats are stored in, for good: every read and write
    /// goes there, whichever project another window has open.
    let projectRoot: String?
    enum ListState { case loading, loaded, unavailable }
    /// Whether the saved chats are listed. Nothing else waits for them.
    @Published private(set) var listState: ListState
    /// Set while an answer from the store is put on screen, which is nothing a
    /// person did.
    var isListing = false
    private var loading: Task<Void, Never>?
    private var loads = 0
    /// Changes on their way, by project: a list made when a project opens again
    /// shares the server with the one before it.
    private static var writes: [String: Int] = [:]
    private var stopsServer = false

    init(
        projectRoot: String?,
        canonicalSessionLoader: @escaping CanonicalSessionLoader = { store in
            try store.listSessions()
        },
        retentionSweeper: @escaping ChatCleanUp.Sweeper = { projectRoot, keep in
            try await NativeHistoryRetention.sweep(projectRoot: projectRoot, keep: keep)
        }
    ) {
        self.projectRoot = projectRoot
        self.canonicalSessionLoader = canonicalSessionLoader
        cleanUp = projectRoot.map { ChatCleanUp(projectRoot: $0, sweeper: retentionSweeper) }
        listState = projectRoot == nil ? .loaded : .loading
    }

    /// Load the project's chats. Every window on the project shares one load: a
    /// new draft must not be replaced by a projection from before its turn.
    func load() async {
        if let loading { return await loading.value }
        guard let projectRoot else { return }
        stopsServer = false
        listState = .loading
        loads &+= 1
        let thisLoad = loads
        let task = Task {
            let isListed = await loadConversations(isFirst: true)
            // The project was closed and opened again meanwhile.
            guard thisLoad == loads else { return }
            guard isListed else {
                listState = .unavailable
                loading = nil
                return
            }
            listState = .loaded
            SpotlightIndexingService.shared.reconcileConversations(conversations, projectRoot: projectRoot)
            detectResumableConversation()
        }
        loading = task
        await task.value
    }

    /// For a window, which shows a chat. It gets an empty one if there is none
    /// yet, or if the person began none while the list was on its way.
    func loadInBackground() {
        Task {
            await load()
            guard listState == .loaded, conversations.isEmpty else { return }
            isListing = true
            createConversation()
            isListing = false
        }
    }

    /// Whether a path names this chat list's project.
    func isFor(_ path: String) -> Bool {
        guard let projectRoot else { return path.isEmpty }
        return path == projectRoot || (!path.isEmpty && ProjectServices.key(path) == ProjectServices.key(projectRoot))
    }

    // MARK: - Session server

    /// Run a change to the stored chats. The project's server outlives its last
    /// window until every change has an answer.
    func write<Value>(_ change: (LocalAgentServerClient) async throws -> Value) async throws -> Value {
        let project = projectRoot.map(ProjectServices.key) ?? ""
        Self.writes[project, default: 0] += 1
        defer {
            let left = Self.writes[project, default: 1] - 1
            Self.writes[project] = left == 0 ? nil : left
            stopUnusedServer()
        }
        return try await change(canonicalSessionClient())
    }

    func lastWindowClosed() {
        // Other processes may change the store before a window opens again.
        loading = nil
        cleanUp?.stop()
        stopsServer = true
        stopUnusedServer()
    }

    private func stopUnusedServer() {
        guard stopsServer, let projectRoot else { return }
        Task {
            // Checked here, after a change made just before the window closed has started.
            guard stopsServer, Self.writes[ProjectServices.key(projectRoot)] == nil,
                  ProjectServices.existing(at: projectRoot)?.hasWindow != true else { return }
            await CompanionWorkspaces.stopServer(projectRoot: projectRoot)
        }
    }

    // MARK: - Conversation Management

    @discardableResult
    func createConversation(title: String = SessionTitleNaming.placeholder) -> UUID {
        let id = UUID()
        let conv = SavedConversation(
            id: id,
            title: title,
            messages: [],
            createdAt: Date(),
            updatedAt: Date(),
            tokenCount: 0,
            lastRunRecordPath: nil,
            history: initialHistory(conversationId: id)
        )
        conversations.insert(conv, at: 0)
        activeConversationId = conv.id
        indexConversation(conv)
        return conv.id
    }

    struct FailedChange {
        let message: String
        let retry: @MainActor () -> Void
    }

    /// Delete a chat and its stored messages. The chat stays listed until the
    /// store has removed it. `deletions` tells everyone who shows it.
    func deleteConversation(id: UUID) {
        let chat = conversation(id: id), sessionID = chat?.canonicalSessionID
        let started = Deletion(chatID: id, sessionID: sessionID, stage: .started)
        deletions.send(started)
        guard let chat, let sessionID else { return removeRow(id: id) }
        waitingDeletions.append(started)
        let retry: @MainActor () -> Void = { [weak self] in self?.deleteConversation(id: id) }
        Task {
            defer { waitingDeletions.removeAll { $0 === started } }
            do {
                for write in started.goalWrites { await write.value }
                try await write { try await $0.deleteCanonicalSession(sessionID: sessionID) }
            } catch {
                chatHistoryLogger.error(
                    "Harn rejected session deletion for \(sessionID, privacy: .public): \(error.localizedDescription)"
                )
                failedChange = FailedChange(message: L10n.Sessions.notDeleted(chat.title), retry: retry)
                return
            }
            await removeDeletedConversation(id: id)
        }
    }

    /// Drop a chat the store has deleted at once, then reload. The reload also
    /// retires any older read that still lists it.
    func removeDeletedConversation(id: UUID) async {
        removeRow(id: id)
        await loadConversations()
    }

    private func removeRow(id: UUID) {
        let sessionID = conversation(id: id)?.canonicalSessionID
        // Asked now, not when the deletion began: the person may have moved on.
        let wasOpen = activeConversationId == id
        conversations.removeAll { $0.id == id }
        SpotlightIndexingService.shared.deleteConversation(id: id, projectRoot: projectRoot)
        deletions.send(.init(chatID: id, sessionID: sessionID, stage: .finished(wasOpen: wasOpen)))
        if wasOpen { activeConversationId = conversations.first?.id }
    }

    /// Clear the Rust-owned project history and then remove every native
    /// projection of the deleted sessions. The durable clear happens first:
    /// native state must never claim the project was forgotten when the owner
    /// reported a partial failure.
    func forgetProjectHistory(projectRoot expectedProjectRoot: String) async throws -> NativeHistoryRetentionReceipt {
        guard let projectRoot = projectRoot?.trimmedNonEmpty else {
            throw NativeHistoryRetentionError.unexpectedProjectRoot
        }
        guard isFor(expectedProjectRoot) else {
            throw NativeHistoryRetentionError.operationSuperseded
        }
        let started = Deletion(chatID: nil, sessionID: nil, stage: .started)
        deletions.send(started)
        waitingDeletions.append(started)
        defer { waitingDeletions.removeAll { $0 === started } }
        await cleanUp?.makeWay()
        let receipt = try await NativeHistoryRetention.clear(
            projectRoot: projectRoot,
            afterTurns: started.stoppedTurns + started.goalWrites
        )
        SpotlightIndexingService.shared.removeAllConversations(projectRoot: projectRoot)
        // A reload keeps chats the store does not list, and these were deleted.
        conversations = []
        deletions.send(.init(chatID: nil, sessionID: nil, stage: .finished(wasOpen: false)))
        activeConversationId = nil
        await loadConversations()
        resumableConversationId = nil
        return receipt
    }

    /// Rename a conversation because a PERSON asked for this name.
    ///
    /// Pins the name in the canonical store, so no generated name can replace
    /// it afterwards, from this surface or any other.
    func renameConversation(id: UUID, title: String) {
        applyTitle(id: id, title: title, pinned: true)
    }

    /// Store a GENERATED name for a conversation.
    ///
    /// Deliberately unpinned: the canonical store keeps a name the user set
    /// instead of taking this one. Never route a person's rename through here.
    func applyDerivedTitle(id: UUID, title: String) {
        applyTitle(id: id, title: title, pinned: false)
    }

    private func applyTitle(id: UUID, title: String, pinned: Bool) {
        if let idx = conversations.firstIndex(where: { $0.id == id }) {
            let oldTitle = conversations[idx].title
            let retry: @MainActor () -> Void = { [weak self] in self?.renameConversation(id: id, title: title) }
            conversations[idx].title = title
            indexConversation(conversations[idx])
            if conversations[idx].history.source == .harnProjection,
               let sessionID = conversations[idx].history.harnSessionId {
                Task {
                    do {
                        try await write {
                            try await $0.updateCanonicalSession(
                                sessionID: sessionID,
                                title: title,
                                // A derived write names no pin intent at all, which
                                // is what lets the store's rule prefer a pinned name.
                                titlePinned: pinned ? true : nil
                            )
                        }
                    } catch {
                        chatHistoryLogger.error(
                            "Harn rejected session rename for \(sessionID, privacy: .public): \(error.localizedDescription)"
                        )
                        if let row = conversations.firstIndex(where: { $0.id == id }), conversations[row].title == title {
                            conversations[row].title = oldTitle
                        }
                        if pinned { failedChange = FailedChange(message: L10n.Sessions.notRenamed(oldTitle), retry: retry) }
                        await loadConversations()
                    }
                }
            }
        }
    }

    func conversation(id: UUID) -> SavedConversation? {
        conversations.first(where: { $0.id == id })
    }

    /// Names already taken by other conversations in this project.
    ///
    /// Fed to the namer as an explicit constraint so a new session does not get
    /// a name that reads the same as one already on screen. Placeholders and
    /// duplicates are dropped, so an empty result means "no constraint" rather
    /// than "a list of nothings".
    func siblingTitles(excluding id: UUID, limit: Int = 10) -> [String] {
        var names: [String] = []
        for conversation in conversations {
            if names.count >= limit { break }
            if conversation.id == id { continue }
            let title = conversation.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if SessionTitleNaming.isPlaceholder(title) { continue }
            if names.contains(where: { $0.caseInsensitiveCompare(title) == .orderedSame }) {
                continue
            }
            names.append(title)
        }
        return names
    }

    func updateDispatcherSummary(id: UUID, summary: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].dispatcherSummary = summary
        conversations[idx].dispatcherSummaryUpdatedAt = Date()
        indexConversation(conversations[idx])
    }

    func updateDispatcherDecision(id: UUID, decision: DispatcherRoutingDecision) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].dispatcherLastDecision = SavedDispatcherDecision(decision)
        indexConversation(conversations[idx])
    }

    func forgetChildHandle(for conversationId: UUID, handle: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        guard var children = conversations[idx].children else { return }
        let originalCount = children.count
        children.removeAll { $0.handle == handle }
        guard children.count != originalCount else { return }
        conversations[idx].children = children.isEmpty ? nil : children
        conversations[idx].updatedAt = Date()
        indexConversation(conversations[idx])
    }

    /// Save current chat entries and the latest Harn run path to the active conversation.
    func saveEntries(
        _ entries: [ChatEntry],
        for conversationId: UUID,
        tokenCount: Int? = nil,
        lastRunRecordPath: String? = nil,
        children: [SubagentHandle]? = nil
    ) {
        guard unreadChats[conversationId] == nil,
              let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        let resolvedRunRecordPath = resolvedRunRecordPath(
            override: lastRunRecordPath,
            existing: conversations[idx].lastRunRecordPath
        )

        conversations[idx].messages = entries.map { entry in
            SavedMessage(
                id: entry.id,
                kind: chatEntryKindString(entry.kind),
                text: entry.text,
                origin: entry.origin.rawValue,
                stream: entry.stream.rawValue,
                toolName: entry.toolName,
                toolInput: entry.toolInput,
                toolInputJson: entry.toolInputJson,
                toolResult: entry.toolResult,
                isToolError: entry.isToolError,
                timestamp: entry.timestamp,
                historyAnchor: entry.historyAnchor,
                callerMessageId: entry.callerMessageId,
                noticeLevel: entry.notice?.level.rawValue,
                noticeCode: entry.notice?.code,
                userTurnContent: entry.userTurnContent,
                displayText: entry.displayText,
                isUnsent: entry.isUnsent
            )
        }
        conversations[idx].updatedAt = Date()

        if let tokenCount = tokenCount {
            conversations[idx].tokenCount = tokenCount
        }
        if let lastRunRecordPath {
            conversations[idx].lastRunRecordPath = lastRunRecordPath.trimmedNonEmpty
        }
        updateHistoryAfterRunRecordChange(at: idx, runRecordPath: resolvedRunRecordPath)
        conversations[idx].children = children

        indexConversation(conversations[idx])
    }

    /// Save immediately without debounce (for app quit, conversation switch)
    func saveEntriesImmediately(
        _ entries: [ChatEntry],
        for conversationId: UUID,
        tokenCount: Int? = nil,
        lastRunRecordPath: String? = nil,
        children: [SubagentHandle]? = nil
    ) {
        saveEntries(
            entries, for: conversationId, tokenCount: tokenCount, lastRunRecordPath: lastRunRecordPath, children: children
        )
    }

    /// Restore entries from a saved conversation
    func restoreEntries(for conversationId: UUID) -> [ChatEntry] {
        guard let conv = conversations.first(where: { $0.id == conversationId }) else { return [] }
        return restoreEntries(from: conv.messages)
    }

    func restoreEntries(from messages: [SavedMessage]) -> [ChatEntry] {
        messages.map { msg in
            let kind: ChatEntryKind = switch msg.kind {
            case "user": .userMessage
            case "assistant": .assistantText
            case "planner_question": .plannerQuestion
            case "planner_plan": .plannerPlan
            case "tool": .toolCall
            case "thinking": .thinkingStep
            case "subagent": .subAgentActivity
            case "exploration": .explorationResult
            case "pipeline_phase": .pipelinePhase
            default: .assistantText
            }
            var entry = ChatEntry(
                id: msg.id,
                kind: kind,
                text: msg.text
            )
            entry.origin = ChatEntryOrigin(rawValue: msg.origin ?? "") ?? (kind == .userMessage ? .ideUser : .system)
            entry.historyAnchor = msg.historyAnchor
            entry.callerMessageId = msg.callerMessageId
            entry.userTurnContent = msg.userTurnContent
            entry.displayText = msg.displayText
            entry.isUnsent = msg.isUnsent
            entry.stream = ChatEntryStream(rawValue: msg.stream ?? "") ?? defaultStream(for: kind)
            entry.isRestoredFromHistory = true
            entry.timestamp = msg.timestamp
            entry.toolName = msg.toolName
            entry.toolInput = msg.toolInput
            entry.toolInputJson = msg.toolInputJson
            entry.toolResult = msg.toolResult
            entry.isToolError = msg.isToolError
            entry.notice = msg.noticeLevel
                .flatMap(TranscriptNoticeLevel.init(rawValue:))
                .map { TranscriptNotice(text: msg.text, level: $0, code: msg.noticeCode) }
            return entry
        }
    }

    private func defaultStream(for kind: ChatEntryKind) -> ChatEntryStream {
        switch kind {
        case .userMessage, .assistantText, .plannerQuestion, .plannerPlan, .artifact:
            return .conversation
        case .toolCall, .explorationResult, .subAgentActivity:
            return .activity
        case .thinkingStep, .pipelinePhase:
            return .internalDebug
        }
    }

    func restoreRunRecordPath(for conversationId: UUID) -> String? {
        conversations.first(where: { $0.id == conversationId })?.lastRunRecordPath
    }

    // MARK: - Resume Detection

    /// Check for a recent conversation that can be resumed (< 24 hours old)
    private func detectResumableConversation() {
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60) // 24 hours ago
        if let recent = conversations.first,
           recent.updatedAt > cutoff,
           !recent.messages.isEmpty {
            resumableConversationId = recent.id
        } else {
            resumableConversationId = nil
        }
    }

    /// Dismiss the resume banner
    func dismissResume() {
        resumableConversationId = nil
    }

    /// Harn journals synchronously at its owning boundary, so there is no
    /// parallel native write queue to drain on quit.
    func flushPendingSave() {}
}
