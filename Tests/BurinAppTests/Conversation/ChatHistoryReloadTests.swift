import AcceptanceSupport
import AppKit
import CSQLite
import SwiftUI
import XCTest
@testable import BurinCore
@testable import BurinApp

/// A history reload may finish at any point around a turn. Cases about a turn
/// send a message through the mounted pane's manager and answer it with the real
/// runtime and a scripted model; the others start from a stored chat. Both read
/// back the screen and the saved chat.
@MainActor
final class ChatHistoryReloadTests: XCTestCase {
    private enum Moment: CaseIterable { case before, during, after }

    private var services: ProjectServices!
    private var history: ChatHistoryService { services.chatHistory }
    private var root: URL!
    private var project: URL!
    private var suite = ""
    private var manager: ConversationManager!
    private var window: NSWindow!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("HistoryReload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        close()
        services = nil
        await ProjectSessionServer.shared.stopAll()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testReplySurvivesAReloadWithASavedChat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for moment in Moment.allCases { try await check(moment, selectsChat: true, fails: false) }
    }

    func testReplySurvivesAReloadWithNoChatSelected() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for moment in Moment.allCases { try await check(moment, selectsChat: false, fails: false) }
    }

    func testReplySurvivesAFailedReload() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for moment in Moment.allCases {
            try await check(moment, selectsChat: true, fails: true)
            try await check(moment, selectsChat: false, fails: true)
        }
    }

    func testChatPickedDuringATurnIsShownWhenTheTurnEnds() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        try await open()
        let first = history.createConversation(title: "First")
        await settle()
        XCTAssertTrue(manager.startTurn("Say hello", images: [], contentBlocks: []))
        try await waitUntil("the message of a running turn") { self.manager.isProcessing && self.shown.contains("Say hello") }
        let second = history.createConversation(title: "Second")
        await settle(0.2)
        XCTAssertTrue(manager.entries.contains { $0.text == "Say hello" }, "a running turn keeps the pane")
        try await waitUntil("the turn to end") { !self.manager.isProcessing }
        await settle()

        XCTAssertEqual(history.activeConversationId, second)
        XCTAssertEqual(manager.savedChatID, second)
        XCTAssertTrue(manager.entries.isEmpty, "the pane must show the selected chat")
        XCTAssertTrue(savedText(first).contains(Self.reply), "the reply belongs to the chat that asked")
        XCTAssertEqual(savedText(second), "")
    }

    func testSideChatKeepsItsTranscriptWhenAnotherChatIsSelected() async throws {
        try await open()
        manager.usesChatHistorySessionGoal = false
        manager.entries = [ChatEntry(kind: .assistantText, text: "Side chat")]
        history.createConversation(title: "Main")
        await settle()
        XCTAssertEqual(manager.entries.map(\.text), ["Side chat"])
    }

    func testSideChatActionsLeaveTheMainChatAlone() async throws {
        try await open()
        let main = history.createConversation(title: "New chat")
        await settle()
        manager.entries = [ChatEntry(kind: .userMessage, text: "Main question")]
        let mainPanel = panel(for: manager)
        mainPanel.saveCurrentConversationImmediately()

        let actions: [(String, (LLMPanelView) -> Void)] = [
            ("mode change", { $0.switchMode(to: $0.conversation.chatMode == .plan ? .agent : .plan) }),
            ("new chat", { $0.newChat() }),
            ("save after a turn", { $0.saveCurrentConversation() }),
            ("save now", { $0.saveCurrentConversationImmediately() }),
            ("dispatcher save", {
                DispatcherConversationController.saveCurrent(conversation: $0.conversation, chatHistory: $0.chatHistory)
            })
        ]
        for (label, action) in actions {
            // The pane the person gets from "Add agent pane".
            let side = mainPanel.makeBlankPane(index: 2).conversation
            side.entries = [ChatEntry(kind: .userMessage, text: "Side question")]
            action(panel(for: side))
            await settle(0.2)
            XCTAssertEqual(savedText(main), "Main question", label)
            XCTAssertEqual(history.conversations.map(\.id), [main], label)
            XCTAssertEqual(history.activeConversationId, main, label)
            XCTAssertEqual(manager.entries.map(\.text), ["Main question"], label)
            if label == "mode change" || label == "new chat" {
                XCTAssertTrue(side.entries.isEmpty, "\(label) must still start the side chat over")
            }
        }
    }

    func testATaskFromASideChatIsNotLinkedToTheMainChat() async throws {
        try await open()
        let main = history.createConversation(title: "Website launch")
        await settle()
        var requests: [DashboardChatTaskRequest] = []
        let side = panel(for: manager).makeBlankPane(index: 2).conversation
        side.entries = [ChatEntry(kind: .userMessage, text: "Side question")]
        panel(for: side) { requests.append($0) }.createTaskFromActiveChat()
        panel(for: manager) { requests.append($0) }.createTaskFromActiveChat()

        XCTAssertEqual(requests.map(\.title), ["Side question", "Website launch"])
        XCTAssertEqual(requests.map(\.conversationID), [nil, main.uuidString])
    }

    func testRewindInASideChatNeverTargetsTheMainChat() async throws {
        try await open()
        let main = history.createConversation(title: "Main")
        await settle()
        let row = try XCTUnwrap(history.conversations.firstIndex { $0.id == main })
        history.conversations[row].history = SavedConversationHistory(
            source: .harnProjection, harnSessionId: "main-session", workspaceRoot: project.path
        )
        var turn = ChatEntry(kind: .userMessage, text: "Main question")
        turn.historyAnchor = HarnHistoryAnchor(sessionId: "main-session", sourceEventId: "event-1")
        turn.callerMessageId = "message-1"
        manager.entries = [turn]
        XCTAssertEqual(manager.rewindableTurns.count, 1)
        let side = panel(for: manager).makeBlankPane(index: 2).conversation
        side.entries = [turn]
        XCTAssertTrue(side.rewindableTurns.isEmpty)
    }

    private func panel(
        for conversation: ConversationManager, onCreateTask: ((DashboardChatTaskRequest) -> Void)? = nil
    ) -> LLMPanelView {
        LLMPanelView(
            conversation: conversation, harnSidebarStore: HarnOrchestratorSidebarStore(),
            onCreateTaskFromChat: onCreateTask
        )
    }

    // MARK: - After a relaunch

    /// Quitting stops the session server, so a relaunch starts with none.
    func testARelaunchBringsBackChatsWithTheirMessagesAndNothingElse() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        try await open()
        history.createConversation(title: "New chat")
        await settle()
        try await send("Say hello", in: manager)
        let main = try XCTUnwrap(manager.representedSessionID)

        let side = panel(for: manager).makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        try await send("Side question", in: side)
        let sideSession = try XCTUnwrap(side.representedSessionID)
        XCTAssertNotEqual(sideSession, main)
        await ProjectSessionServer.shared.stopAll()
        // Earlier versions left sessions without any message behind, newer than the chats.
        try changeStore("""
            CREATE TEMP TABLE one AS SELECT * FROM sessions WHERE id = '\(main)';
            UPDATE one SET id = 'empty', title = NULL, event_count = 0, last_event_id = NULL, updated_at_ms = updated_at_ms + 60000;
            INSERT INTO sessions SELECT * FROM one;
            """)

        let relaunched = ChatHistoryService(projectRoot: project.path)
        await relaunched.loadConversations()
        XCTAssertEqual(Set(relaunched.conversations.compactMap(\.history.harnSessionId)), [main, sideSession])
        // The side chat is newer, but the main pane was showing the other one.
        XCTAssertEqual(relaunched.activeCanonicalSessionID(), main)
        for (session, prompt) in [(sideSession, "Side question"), (main, "Say hello")] {
            let row = try XCTUnwrap(relaunched.conversations.first { $0.history.harnSessionId == session })
            relaunched.activeConversationId = row.id
            try await waitUntil("the messages of \(prompt)", timeout: 45) {
                relaunched.conversation(id: row.id)?.messages.contains { $0.text.contains(Self.reply) } == true
            }
            let restored = try XCTUnwrap(relaunched.conversation(id: row.id))
            XCTAssertEqual(
                restored.messages.filter { $0.stream == "conversation" }.map(\.text), [prompt, Self.reply], "exactly what was on screen"
            )
            XCTAssertFalse(SessionTitleNaming.isPlaceholder(restored.title), "\(prompt) is listed as \(restored.title)")
        }
    }

    func testMessagesThatCannotBeReadAreNeverShownOrSavedAsAnEmptyChat() async throws {
        try await checkUnreadMessages(thenSends: nil)
    }

    func testATurnInAChatThatCannotBeReadKeepsItsEarlierMessages() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        try await checkUnreadMessages(thenSends: "Second question")
    }

    private func checkUnreadMessages(thenSends next: String?) async throws {
        try await open()
        try await chat("Say hello")
        try await relaunch { _ in throw LocalAgentServerError.transport("no server") }
        let chat = try XCTUnwrap(history.activeConversationId)
        try await waitUntil("the read to fail") { self.history.unreadChats[chat] == .failed }
        try await waitUntil("the pane to say so") {
            guard let words = try? self.words() else { return false }
            return words.localizedCaseInsensitiveContains("could not be loaded") && words.contains("Retry")
        }
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertFalse(panel(for: manager).canTakeImport, "the import could not be saved")

        // Every way the pane saves, and a new turn, all while nothing is loaded.
        panel(for: manager).saveCurrentConversation()
        panel(for: manager).saveCurrentConversationImmediately()
        DispatcherConversationController.saveCurrent(conversation: manager, chatHistory: history)
        if let next { try await send(next, in: manager) }
        XCTAssertNotNil(history.unreadChats[chat], "the new turn alone is not this chat")

        history.sessionServer = CompanionWorkspaces.canonicalClient
        history.hydrateOpenedChat()
        try await waitUntil("every message") {
            self.manager.entries.filter { $0.kind == .userMessage }.map(\.text) == ["Say hello"] + (next.map { [$0] } ?? [])
        }
        await settle()
        XCTAssertNil(history.unreadChats[chat])
        XCTAssertTrue(panel(for: manager).canTakeImport)
        XCTAssertFalse(try words().localizedCaseInsensitiveContains("could not be loaded"))
        panel(for: manager).saveCurrentConversationImmediately()
        XCTAssertTrue(savedText(chat).contains("Say hello") && savedText(chat).contains(next ?? "Say hello"))
        XCTAssertEqual(try allSessions().filter { $0 == manager.representedSessionID }.count, 1)
    }

    func testARelaunchOpensTheChatLastUsedNotTheNewest() async throws {
        try await open()
        let first = try await chat("Say hello")
        let session = try XCTUnwrap(manager.representedSessionID)
        try await chat("Newer question")
        XCTAssertNotEqual(manager.representedSessionID, session)
        history.activeConversationId = first
        await settle()
        try await relaunch()
        XCTAssertEqual(history.activeCanonicalSessionID(), session)
        try await waitUntil("its messages") { self.shown.contains("Say hello") && self.shown.contains(Self.reply) }
        XCTAssertEqual(manager.representedSessionID, session, "the next message continues the same chat")
    }

    func testANewChatWithNothingWrittenSurvivesAReload() async throws {
        try await open()
        try await chat("Say hello")
        let empty = history.createConversation(title: "New chat")
        await history.loadConversations()
        XCTAssertEqual(history.activeConversationId, empty)
        XCTAssertEqual(history.conversations.count, 2)
        XCTAssertNil(history.unreadChats[empty])
    }

    /// Everything a new process starts without: the server and the list.
    private func relaunch(
        server: @escaping @MainActor (String) async throws -> LocalAgentServerClient = CompanionWorkspaces.canonicalClient
    ) async throws {
        await ProjectSessionServer.shared.stopAll()
        close()
        services = nil
        XCTAssertNil(ProjectServices.existing(at: project.path), "a closed project is read again when it opens")
        services = .at(project.path)
        history.sessionServer = server
        try await mount()
        await history.loadConversations()
        await settle()
    }

    func testARatingFollowsTheChatItWasGivenIn() async throws {
        try await open()
        try await chat("Say hello")
        let main = try XCTUnwrap(manager.representedSessionID)
        let log = FeedbackService(logPath: root.appendingPathComponent("feedback.jsonl").path)
        let side = panel(for: manager).makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }

        side.recordFeedback(rating: .bad, comment: "No session yet", service: log)
        try await waitUntil("the first rating") { log.feedbackLog.count == 1 }
        XCTAssertEqual(log.feedbackLog.last?.conversationId, "")
        XCTAssertNil(log.feedbackLog.last?.canonicalEventId)

        let sideSession = try await StoredChats.add("Side question", reply: Self.reply, to: project)
        side.representedSessionID = sideSession
        side.recordFeedback(rating: .good, comment: "Side", service: log)
        try await waitUntil("the side rating") { log.feedbackLog.count == 2 }
        XCTAssertEqual(log.feedbackLog.last?.conversationId, sideSession)
        XCTAssertNotNil(log.feedbackLog.last?.canonicalEventId)

        manager.recordFeedback(rating: .good, comment: "Main", service: log)
        try await waitUntil("the main rating") { log.feedbackLog.count == 3 }
        XCTAssertEqual(log.feedbackLog.last?.conversationId, main)
        XCTAssertNotNil(log.feedbackLog.last?.canonicalEventId)
    }

    /// What the pane tells assistive clients. Recognizing its picture misread small
    /// text on a Mac without a Retina screen.
    private func words() throws -> String {
        AccessibilityProbe.enable(for: self)
        return AccessibilityProbe.texts(in: try XCTUnwrap(window.contentView), inside: window.frame).joined(separator: "\n")
    }

    /// A stored chat, opened in the pane. No agent runs, so this works in CI.
    @discardableResult
    private func chat(_ question: String) async throws -> UUID {
        let session = try await StoredChats.add(question, reply: Self.reply, to: project)
        await history.loadConversations()
        let row = try XCTUnwrap(history.conversations.first { $0.canonicalSessionID == session }?.id)
        panel(for: manager).switchToChat(row)
        try await waitUntil("\(question) on screen") { self.shown.contains(question) && self.shown.contains(Self.reply) }
        XCTAssertEqual(manager.representedSessionID, session)
        return row
    }

    private func send(_ prompt: String, in conversation: ConversationManager) async throws {
        XCTAssertTrue(conversation.startTurn(prompt, images: [], contentBlocks: []))
        try await waitUntil("the turn to end") { !conversation.isProcessing && !conversation.admittingTurn }
        XCTAssertTrue(conversation.entries.contains { $0.text.contains(Self.reply) }, prompt)
        await settle(1)
    }

    /// Every stored session, read past the filter under test.
    private func allSessions() throws -> [String] {
        var database: OpaquePointer?
        let path = HarnCanonicalSessionStore(projectRoot: project).databaseURL.path
        XCTAssertEqual(sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT id FROM sessions", -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { ids.append(String(cString: sqlite3_column_text(statement, 0))) }
        return ids
    }

    // MARK: - What a reload may drop

    func testDeletedChatsGoAndALateReadCannotBringThemBack() async throws {
        let store = HeldStore([Self.session("keep"), Self.session("gone")])
        let service = store.service(root: "/tmp/reload-a")
        await service.loadConversations()
        XCTAssertEqual(service.conversations.count, 2)
        let gone = try XCTUnwrap(service.conversations.first { $0.history.harnSessionId == "gone" }?.id)
        service.activeConversationId = gone

        // This read lists the chat, then waits while the person deletes it.
        store.hold()
        let late = Task { await service.loadConversations() }
        try await store.waitForHeldRead()
        store.sessions = [Self.session("keep")]
        await service.removeDeletedConversation(id: gone)
        XCTAssertEqual(service.conversations.map(\.history.harnSessionId), ["keep"])
        store.release()
        _ = await late.value
        XCTAssertEqual(service.conversations.map(\.history.harnSessionId), ["keep"], "a late read must not restore it")
        XCTAssertEqual(service.activeCanonicalSessionID(), "keep")

        // Deleted by another process: only the store knows.
        store.sessions = []
        let draft = service.createConversation(title: "Draft")
        await service.loadConversations()
        XCTAssertEqual(service.conversations.map(\.id), [draft])
    }

    func testAFailedReloadKeepsTheListAndSaysSo() async throws {
        let store = HeldStore([Self.session("keep")])
        let service = store.service(root: "/tmp/reload-a")
        await service.loadConversations()
        let selected = service.activeConversationId
        let notices = NotificationManager.shared.notifications.count
        store.fails = true
        await service.loadConversations()
        XCTAssertEqual(service.conversations.map(\.history.harnSessionId), ["keep"])
        XCTAssertEqual(service.activeConversationId, selected)
        XCTAssertEqual(NotificationManager.shared.notifications.count, notices + 1)
    }

    private static func session(_ id: String) -> HarnCanonicalSession {
        HarnCanonicalSession(
            id: id, title: id, cwd: nil, model: nil, sessionType: nil, projectScope: nil, parentSessionID: nil,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), status: "closed",
            eventCount: 1, lastEventID: nil, inputTokens: 0, outputTokens: 0, costUSDMicros: 0
        )
    }

    // MARK: - One turn, one reload

    private static let reply = "Hello from the scripted model."

    private func check(_ moment: Moment, selectsChat: Bool, fails: Bool, line: UInt = #line) async throws {
        let label = "\(moment), chat selected: \(selectsChat), load fails: \(fails)"
        try await open()
        defer { close() }
        if selectsChat { history.createConversation(title: "New chat") } else { XCTAssertNil(history.activeConversationId) }
        await settle()
        let prompt = "Say hello"

        // The held read answers with what the store listed when it began.
        let gate = DispatchSemaphore(value: 0)
        let began = expectation(description: "history read began")
        began.assertForOverFulfill = false
        history.canonicalSessionLoader = { store in
            let sessions = try store.listSessions()
            began.fulfill()
            _ = gate.wait(timeout: .now() + 60)
            gate.signal()
            if fails { throw CocoaError(.fileReadCorruptFile) }
            return sessions
        }
        var reload: Task<Void, Never>?
        if moment != .after {
            reload = Task { await history.loadConversations() }
            await fulfillment(of: [began], timeout: 10)
        }
        if moment == .before { gate.signal(); await reload?.value; await settle() }

        XCTAssertTrue(manager.startTurn(prompt, images: [], contentBlocks: []), label, line: line)
        if moment == .during {
            try await waitUntil("the turn to start") { self.manager.isProcessing }
            gate.signal()
            await reload?.value
            XCTAssertTrue(manager.isProcessing, "\(label): the reload must land inside the turn", line: line)
        }
        try await waitUntil("the turn to end") { !self.manager.isProcessing && !self.manager.admittingTurn }
        XCTAssertTrue(shown.contains(Self.reply), "\(label): the scripted reply never arrived: \(shown)", line: line)
        if moment == .after {
            gate.signal()
            await history.loadConversations()
            await fulfillment(of: [began], timeout: 1)
        }
        await settle(1)

        XCTAssertTrue(shown.contains(prompt) && shown.contains(Self.reply), "\(label): on screen: \(shown)", line: line)
        guard let selected = history.activeConversationId else {
            return XCTFail("\(label): no chat holds the reply", line: line)
        }
        XCTAssertTrue(savedText(selected).contains(Self.reply), "\(label): saved: \(savedText(selected))", line: line)
        XCTAssertEqual(manager.savedChatID, selected, label, line: line)
        // The next message must continue this session, not start another.
        let session = try XCTUnwrap(manager.representedSessionID, label, line: line)
        XCTAssertEqual(history.activeCanonicalSessionID(), session, label, line: line)

        // One row per chat, now and in the list a relaunch reads.
        await history.loadConversations()
        XCTAssertEqual(rows(of: session, prompt: prompt, in: history), 1, label, line: line)
        XCTAssertEqual(history.activeConversationId, selected, label, line: line)
        let relaunched = ChatHistoryService(projectRoot: project.path)
        await relaunched.loadConversations()
        XCTAssertEqual(rows(of: session, prompt: prompt, in: relaunched), 1, "\(label): relaunch", line: line)
    }

    /// Rows for this chat: its session, or a leftover draft holding its messages.
    private func rows(of session: String, prompt: String, in history: ChatHistoryService) -> Int {
        history.conversations.count { row in
            row.history.harnSessionId == session || row.messages.contains { $0.text == prompt }
        }
    }

    private var shown: String { manager.entries.map(\.text).joined(separator: "\n") }

    private func savedText(_ id: UUID) -> String {
        history.conversation(id: id)?.messages.map(\.text).joined(separator: "\n") ?? ""
    }

    // MARK: - Project and pane

    private func open(at folder: URL? = nil) async throws {
        project = folder ?? root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let fixture = root.appendingPathComponent("reply.jsonl")
        try """
        {"schemaVersion":1,"strictScopes":false}
        {"id":"other","scope":"default","consume":"sticky","match":"*","text":"ok"}
        {"id":"judge","scope":"completion.judge","consume":"sticky","match":"*",\
        "text":"{\\"verdict\\":\\"done\\",\\"detail\\":\\"Checked.\\"}"}
        {"id":"reply","scope":"agent.main","consume":"sticky","match":"*","text":"\(Self.reply)\\n\\n##DONE##"}

        """.write(to: fixture, atomically: true, encoding: .utf8)
        _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path)
        services = .at(project.path)
        await history.load()
        XCTAssertTrue(history.conversations.isEmpty)
        try await mount()
    }

    private func mount() async throws {
        let fixture = root.appendingPathComponent("reply.jsonl")
        suite = "HistoryReload-\(UUID().uuidString)"
        manager = ConversationManager(
            defaults: try XCTUnwrap(TestUserDefaults.suite(suite)), workspaceSideEffectsEnabled: false
        )
        manager.configure(apiKey: "", projectRoot: project.path)
        manager.isInWindow = true
        let settings = TestbenchRunSettingsStore.shared
        settings.configure(projectRoot: project.path)
        settings.setMockFixturePath(fixture.path)
        settings.setMode(.mock)

        let host = NSHostingView(rootView: LLMPanelView(
            conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore()
        ).frame(width: 420, height: 760))
        host.frame = CGRect(x: 0, y: 0, width: 420, height: 760)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        await settle()
    }

    private func close() {
        window?.contentView = nil
        window?.close()
        window = nil
        manager?.isInWindow = false
        manager?.cancelCurrentOperation()
        manager?.workspaceRuntime.retire()
        manager = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func settle(_ seconds: TimeInterval = 0.4) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 90, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(label): \(shown)")
                throw CancellationError()
            }
            window?.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

extension ChatHistoryReloadTests {
    func testAChatThatIsSlowToLoadSaysSo() async throws {
        try await open()
        try await chat("Say hello")
        let isHeld = MutexBox(initialState: true)
        try await relaunch { root in
            while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
            return try await CompanionWorkspaces.canonicalClient(projectRoot: root)
        }
        await settle(1)
        XCTAssertTrue(try words().contains("Loading messages"))
        XCTAssertFalse(panel(for: manager).canTakeImport)
        isHeld.withLock { $0 = false }
        try await waitUntil("the messages") { self.shown.contains("Say hello") }
        await settle()
        XCTAssertFalse(try words().contains("Loading messages"))
    }

    /// Chats without a title are listed under their first message. Finding it
    /// must not read every one of those chats at launch.
    func testManyUntitledChatsAreNamedWithoutReadingThem() async throws {
        try await open()
        try await chat("Say hello")
        let main = try XCTUnwrap(manager.representedSessionID)
        try copySession(main, times: 200)

        var longestStall: TimeInterval = 0
        let ticker = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                longestStall = max(longestStall, Date().timeIntervalSince(last))
                last = Date()
            }
        }
        defer { ticker.cancel() }
        for start in ["with no server", "with a server"] {
            if start == "with no server" { await ProjectSessionServer.shared.stopAll() }
            history.conversations = []
            history.activeConversationId = nil
            history.unreadChats = [:]
            manager.clearConversation()
            await settle()
            longestStall = 0
            let began = Date()
            await history.loadConversations()
            try await waitUntil("the open chat") { self.shown.contains("Say hello") && self.shown.contains(Self.reply) }
            let opened = Date().timeIntervalSince(began)
            try await waitUntil("the names") { self.history.conversations.allSatisfy { $0.title == "Say hello" } }
            FileHandle.standardError.write(Data("""
            UNTITLED \(start): open \(Int(opened * 1000)) ms, named \(Int(Date().timeIntervalSince(began) * 1000)) ms, \
            longest stall \(Int(longestStall * 1000)) ms\n
            """.utf8))
        }
        XCTAssertEqual(history.conversations.count, 201)
        XCTAssertEqual(manager.representedSessionID, main)
        await settle(1)
        XCTAssertEqual(history.unreadChats.count, 200, "only the open chat is read")
    }

    private func copySession(_ id: String, times: Int) throws {
        var sql = "BEGIN; UPDATE sessions SET title = NULL WHERE id = '\(id)';"
        sql += "CREATE TEMP TABLE one AS SELECT * FROM sessions WHERE id = '\(id)';"
        sql += "CREATE TEMP TABLE its AS SELECT * FROM session_events WHERE session_id = '\(id)';"
        for _ in 0..<times {
            let copy = UUID().uuidString.lowercased()
            sql += "UPDATE one SET id = '\(copy)'; INSERT INTO sessions SELECT * FROM one;"
            sql += "UPDATE its SET session_id = '\(copy)'; INSERT INTO session_events SELECT * FROM its;"
        }
        try changeStore(sql + "COMMIT;")
    }

    private func changeStore(_ sql: String) throws {
        var database: OpaquePointer?
        let path = HarnCanonicalSessionStore(projectRoot: project).databaseURL.path
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    /// Two processes, run by hand: the first holds real turns
    /// and then dies without cleaning up, the second is the relaunch.
    /// Set BURIN_RELAUNCH_PROOF to a new folder and run it twice.
    func testChatsSurviveTheAppBeingKilled() async throws {
        guard let folder = ProcessInfo.processInfo.environment["BURIN_RELAUNCH_PROOF"] else {
            throw XCTSkip("Needs two processes; see the comment above.")
        }
        let record = URL(fileURLWithPath: folder).appendingPathComponent("sessions.json")
        let openChats = URL(fileURLWithPath: folder).appendingPathComponent("open-chats.json")
        let shared = URL(fileURLWithPath: folder).resolvingSymlinksInPath().appendingPathComponent("project")
        guard let data = try? Data(contentsOf: record) else {
            try await open(at: shared)
            history.createConversation(title: "New chat")
            await settle()
            try await send("Say hello", in: manager)
            let side = panel(for: manager).makeBlankPane(index: 2).conversation
            try await send("Side question", in: side)
            _ = try await CompanionWorkspaces.canonicalClient(projectRoot: shared.path).listSessions(limit: 1)
            try JSONEncoder().encode([manager.representedSessionID, side.representedSessionID]).write(to: record)
            // Each test process has its own settings, so these are carried over by hand.
            let settings = UserDefaults.standard.dictionary(forKey: "burin_lastOpenChatSessions") as? [String: String]
            try JSONEncoder().encode(XCTUnwrap(settings)).write(to: openChats)
            kill(getpid(), SIGKILL)
            return
        }
        let sessions = try JSONDecoder().decode([String].self, from: data)
        let settings = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: openChats))
        UserDefaults.standard.set(settings, forKey: "burin_lastOpenChatSessions")
        project = shared
        services = .at(shared.path)
        try await mount()
        let launched = Date()
        await history.loadConversations()
        try await waitUntil("the last chat on screen") { self.shown.contains("Say hello") && self.shown.contains(Self.reply) }
        FileHandle.standardError.write(Data("RELAUNCH messages after \(Int(Date().timeIntervalSince(launched) * 1000)) ms\n".utf8))
        XCTAssertEqual(manager.representedSessionID, sessions[0])
        try await waitUntil("both names") {
            Set(self.history.conversations.map(\.title)) == ["Say hello", "Side question"]
        }

        let row = { (session: String) in self.history.conversations.first { $0.history.harnSessionId == session } }
        let main = try XCTUnwrap(row(sessions[0])), side = try XCTUnwrap(row(sessions[1]))
        history.renameConversation(id: main.id, title: "Greeting")
        let store = HarnCanonicalSessionStore(projectRoot: shared)
        try await waitUntil("the name to be stored") { (try? store.listSessions())?.contains { $0.title == "Greeting" } == true }
        let log = FeedbackService(logPath: root.appendingPathComponent("feedback.jsonl").path)
        manager.recordFeedback(rating: .good, comment: "", service: log)
        try await waitUntil("the rating") { log.feedbackLog.last?.canonicalEventId != nil }
        XCTAssertEqual(log.feedbackLog.last?.conversationId, sessions[0])
        history.deleteConversation(id: side.id)
        try await waitUntil("the side chat to go") { (try? store.listSessions())?.map(\.id) == [sessions[0]] }
        try await send("And again", in: manager)
        XCTAssertEqual(manager.representedSessionID, sessions[0], "the next message continues the same session")
        XCTAssertEqual(try store.listSessions().map(\.id), [sessions[0]])
    }
}

/// A session store whose next read can be held after it has its answer.
private final class HeldStore: @unchecked Sendable {
    private struct State { var sessions: [HarnCanonicalSession]; var fails = false; var holds = false; var held = false }
    private let state: MutexBox<State>
    private let gate = DispatchSemaphore(value: 0)
    init(_ sessions: [HarnCanonicalSession]) { state = MutexBox(initialState: State(sessions: sessions)) }

    var sessions: [HarnCanonicalSession] {
        get { state.withLock { $0.sessions } }
        set { state.withLock { $0.sessions = newValue } }
    }
    var fails: Bool {
        get { state.withLock { $0.fails } }
        set { state.withLock { $0.fails = newValue } }
    }
    func hold() { state.withLock { $0.holds = true } }
    func release() { gate.signal() }

    func waitForHeldRead() async throws {
        for _ in 0..<500 where !state.withLock({ $0.held }) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(state.withLock { $0.held })
    }

    @MainActor func service(root: String) -> ChatHistoryService {
        let service = ChatHistoryService(projectRoot: root, canonicalSessionLoader: { [self] _ in
            let (answer, holds) = state.withLock { state in
                let holds = state.holds
                state.holds = false
                state.held = state.held || holds
                return (state, holds)
            }
            if holds { _ = gate.wait(timeout: .now() + 10) }
            if answer.fails { throw CocoaError(.fileReadCorruptFile) }
            return answer.sessions
        }, retentionSweeper: { _, _ in throw CocoaError(.featureUnsupported) })
        return service
    }
}
