import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinCore
@testable import BurinApp

/// A history reload may finish at any point around a turn. Each case sends a
/// message through the mounted pane's manager, answers it with the real runtime
/// and a scripted model, and reads back both the screen and the saved chat.
@MainActor
final class ChatHistoryReloadTests: XCTestCase {
    private enum Moment: CaseIterable { case before, during, after }

    private let history = ChatHistoryService.shared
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
        history.canonicalSessionLoader = { try $0.listSessions() }
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testReplySurvivesAReloadWithASavedChat() async throws {
        for moment in Moment.allCases { try await check(moment, selectsChat: true, fails: false) }
    }

    func testReplySurvivesAReloadWithNoChatSelected() async throws {
        for moment in Moment.allCases { try await check(moment, selectsChat: false, fails: false) }
    }

    func testReplySurvivesAFailedReload() async throws {
        for moment in Moment.allCases {
            try await check(moment, selectsChat: true, fails: true)
            try await check(moment, selectsChat: false, fails: true)
        }
    }

    func testChatPickedDuringATurnIsShownWhenTheTurnEnds() async throws {
        try await open()
        let first = history.createConversation(title: "First")
        await settle()
        XCTAssertTrue(manager.startTurn("Say hello", images: [], contentBlocks: []))
        try await waitUntil("the turn to start") { self.manager.isProcessing }
        let second = history.createConversation(title: "Second")
        await settle(0.2)
        XCTAssertTrue(manager.entries.contains { $0.text == "Say hello" }, "a running turn keeps the pane")
        try await waitUntil("the turn to end") { !self.manager.isProcessing }
        await settle()

        XCTAssertEqual(history.activeConversationId, second)
        XCTAssertEqual(manager.savedConversationID, second)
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
        await late.value
        XCTAssertEqual(service.conversations.map(\.history.harnSessionId), ["keep"], "a late read must not restore it")
        XCTAssertEqual(service.activeCanonicalSessionID(), "keep")

        // Deleted by another process: only the store knows.
        store.sessions = []
        let draft = service.createConversation(title: "Draft")
        await service.loadConversations()
        XCTAssertEqual(service.conversations.map(\.id), [draft])
    }

    func testAProjectChangeClearsTheListAndIgnoresTheOldLoad() async throws {
        let store = HeldStore([Self.session("old")])
        let service = store.service(root: "/tmp/reload-a")
        await service.loadConversations()
        service.createConversation(title: "Draft")
        store.hold()
        let late = Task { await service.loadConversations() }
        try await store.waitForHeldRead()
        store.sessions = []
        await service.configure(projectRoot: "/tmp/reload-b")
        XCTAssertTrue(service.conversations.isEmpty)
        store.release()
        await late.value
        XCTAssertTrue(service.conversations.isEmpty)
        XCTAssertNil(service.activeConversationId)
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
        XCTAssertEqual(manager.savedConversationID, selected, label, line: line)
        // The next message must continue this session, not start another.
        let session = try XCTUnwrap(manager.representedSessionID, label, line: line)
        XCTAssertEqual(history.activeCanonicalSessionID(), session, label, line: line)

        // One row per chat, now and in the list a relaunch reads.
        await history.loadConversations()
        XCTAssertEqual(rows(of: session, prompt: prompt, in: history), 1, label, line: line)
        XCTAssertEqual(history.activeConversationId, selected, label, line: line)
        let relaunched = ChatHistoryService()
        relaunched.projectRoot = project.path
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

    private func open() async throws {
        project = root.appendingPathComponent(UUID().uuidString)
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
        history.canonicalSessionLoader = { try $0.listSessions() }
        await history.configure(projectRoot: project.path)
        XCTAssertTrue(history.conversations.isEmpty)

        suite = "HistoryReload-\(UUID().uuidString)"
        manager = ConversationManager(
            defaults: try XCTUnwrap(TestUserDefaults.suite(suite)), workspaceSideEffectsEnabled: false
        )
        manager.configure(apiKey: "", projectRoot: project.path)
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
        let service = ChatHistoryService(canonicalSessionLoader: { [self] _ in
            let (answer, holds) = state.withLock { state in
                let holds = state.holds
                state.holds = false
                state.held = state.held || holds
                return (state, holds)
            }
            if holds { _ = gate.wait(timeout: .now() + 10) }
            if answer.fails { throw CocoaError(.fileReadCorruptFile) }
            return answer.sessions
        }, retentionSweeper: { _ in throw CocoaError(.featureUnsupported) })
        service.projectRoot = root
        return service
    }
}
