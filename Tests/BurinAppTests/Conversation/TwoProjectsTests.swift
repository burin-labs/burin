import AcceptanceSupport
import CSQLite
import SwiftUI
import XCTest
@testable import BurinCore
@testable import BurinApp

/// Two windows open on two projects. Whatever the person does in one window is
/// stored in that window's project, and the other window does not notice.
@MainActor
final class TwoProjectsTests: XCTestCase {
    private static let reply = "Hello from the scripted model."

    /// What a person sees of one project: its window, pane and chats.
    private struct Pane {
        let folder: URL
        let manager: ConversationManager
        let window: NSWindow
        let suite: String
        let composer: ComposerState
        @MainActor var history: ChatHistoryService { manager.chatHistory }
        @MainActor var panel: LLMPanelView {
            LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())
        }
        @MainActor var questions: [String] { manager.entries.filter { $0.kind == .userMessage }.map(\.text) }
    }

    private var root: URL!
    private var panes: [Pane] = []
    private var holdsServer = false
    private var holdsGoal = false

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("TwoProjects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        {"schemaVersion":1,"strictScopes":false}
        {"id":"other","scope":"default","consume":"sticky","match":"*","text":"ok"}
        {"id":"judge","scope":"completion.judge","consume":"sticky","match":"*",\
        "text":"{\\"verdict\\":\\"done\\",\\"detail\\":\\"Checked.\\"}"}
        {"id":"reply","scope":"agent.main","consume":"sticky","match":"*","text":"\(Self.reply)\\n\\n##DONE##"}

        """.write(to: root.appendingPathComponent("reply.jsonl"), atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        for pane in panes { close(pane) }
        await ProjectSessionServer.shared.stopAll()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testEachWindowKeepsItsOwnChats() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let alpha = try await open("alpha")
        let beta = try await open("beta")
        let betaChat = beta.history.createConversation(title: "New chat")
        try await send("Beta one", in: beta)
        XCTAssertTrue(alpha.history.conversations.isEmpty, "the second window's chats are not the first's")

        // The first window had no chat yet.
        try await send("Alpha one", in: alpha)
        XCTAssertEqual(beta.questions, ["Beta one"])
        XCTAssertEqual(savedQuestions(beta), ["Beta one"])
        alpha.panel.newChat()
        await settle()
        XCTAssertEqual(beta.history.activeConversationId, betaChat, "a new chat in one window leaves the other's open")
        XCTAssertEqual(beta.history.conversations.count, 1)
        try await send("Alpha two", in: alpha)
        try await send("Beta two", in: beta)
        XCTAssertEqual(beta.questions, ["Beta one", "Beta two"])

        for text in ["Alpha one", "Alpha two"] { try assertStored(text, in: alpha, notIn: beta) }
        for text in ["Beta one", "Beta two"] { try assertStored(text, in: beta, notIn: alpha) }
        XCTAssertEqual(try sessions(holding: "Beta one", in: beta), try sessions(holding: "Beta two", in: beta))
        XCTAssertNotEqual(try sessions(holding: "Alpha one", in: alpha), try sessions(holding: "Alpha two", in: alpha))
    }

    func testEachWindowShowsAndStoresItsOwnChats() async throws {
        let alpha = try await open("alpha")
        let beta = try await open("beta")
        let betaChat = try await chat("Beta one", in: beta)
        XCTAssertTrue(alpha.history.conversations.isEmpty, "the second window's chats are not the first's")
        try await chat("Alpha one", in: alpha)
        alpha.panel.newChat()
        await settle()
        try await chat("Alpha two", in: alpha)
        XCTAssertEqual(beta.questions, ["Beta one"])
        XCTAssertEqual(beta.history.activeConversationId, betaChat, "a new chat in one window leaves the other's open")
        XCTAssertEqual(beta.history.conversations.count, 1)
        for text in ["Alpha one", "Alpha two"] { try assertStored(text, in: alpha, notIn: beta) }
        try assertStored("Beta one", in: beta, notIn: alpha)
    }

    func testAChatOfAnotherProjectIsRefused() async throws {
        let alpha = try await open("alpha")
        let beta = try await open("beta")
        try await chat("Alpha one", in: alpha)
        try await chat("Beta one", in: beta)
        let session = alpha.manager.representedSessionID
        let foreign = try XCTUnwrap(beta.history.activeConversationId)

        alpha.panel.switchToChat(foreign)
        DispatcherConversationController.restore(conversation: alpha.manager, chatHistory: alpha.history, id: foreign)
        alpha.panel.closeChat(foreign)
        alpha.history.renameConversation(id: foreign, title: "Wrong")
        await settle(1)
        XCTAssertEqual(alpha.questions, ["Alpha one"])
        XCTAssertEqual(alpha.manager.representedSessionID, session)
        try assertStored("Alpha one", in: alpha, notIn: beta)
        XCTAssertEqual(try stored(in: beta).map(\.id), [beta.manager.representedSessionID])
        XCTAssertNotEqual(try stored(in: beta).first?.title, "Wrong")
    }

    func testNamesRatingsAndDeletionStayInTheirProject() async throws {
        let alpha = try await open("alpha")
        let beta = try await open("beta")
        try await chat("Alpha one", in: alpha)
        try await chat("Beta one", in: beta)
        let session = try XCTUnwrap(alpha.manager.representedSessionID)
        let chat = try XCTUnwrap(alpha.manager.savedChatID)

        alpha.history.applyDerivedTitle(id: chat, title: "Generated")
        try await waitUntil("the generated name") { try self.stored(in: alpha).first?.title == "Generated" }
        alpha.history.renameConversation(id: chat, title: "Chosen")
        try await waitUntil("the chosen name") { try self.stored(in: alpha).first?.title == "Chosen" }

        let log = FeedbackService(logPath: root.appendingPathComponent("feedback.jsonl").path)
        alpha.manager.recordFeedback(rating: .good, comment: "Rated in alpha", service: log)
        try await waitUntil("the rating") { log.feedbackLog.last?.canonicalEventId != nil }
        XCTAssertEqual(log.feedbackLog.last?.conversationId, session)
        try assertStored("Rated in alpha", in: alpha, notIn: beta)

        alpha.panel.closeChat(chat)
        try await waitUntil("the chat to go") { try self.stored(in: alpha).isEmpty }
        XCTAssertEqual(try stored(in: beta).map(\.id), [beta.manager.representedSessionID])
        XCTAssertNotEqual(try stored(in: beta).first?.title, "Chosen")
        XCTAssertEqual(beta.questions, ["Beta one"])
    }

    /// The change is still on its way when the window leaves the project.
    func testAChangeOnItsWayReachesTheProjectItWasMadeIn() async throws {
        let alpha = try await open("alpha")
        try await chat("Alpha one", in: alpha)
        let chat = try XCTUnwrap(alpha.manager.savedChatID)
        await ProjectSessionServer.shared.stopAll()
        let other = root.appendingPathComponent("beta")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        alpha.history.renameConversation(id: chat, title: "Sent while leaving")
        alpha.manager.configure(apiKey: "", projectRoot: other.path)
        await alpha.history.load()
        XCTAssertTrue(alpha.history.isFor(other.path))
        try await waitUntil("the name") { try self.stored(in: alpha).first?.title == "Sent while leaving" }
        XCTAssertEqual(try HarnCanonicalSessionStore(projectRoot: other).listSessions().map(\.title), [])
        try await waitUntil("the server to stop") { await self.serverCount() == 0 }
    }

    func testTheServerStopsWithTheLastWindowOnItsProject() async throws {
        let first = try await open("alpha")
        try await chat("Alpha one", in: first)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first.folder)
        let second = try await open("link")
        XCTAssertTrue(first.history === second.history, "one folder has one chat history, however it is spelled")
        XCTAssertEqual(second.history.conversations.count, 1)
        _ = try await first.history.canonicalSessionClient()
        let beta = try await open("beta")
        try await chat("Beta one", in: beta)
        _ = try await beta.history.canonicalSessionClient()
        await settle()
        var running = await serverCount()
        XCTAssertEqual(running, 2, "another project opening stops nothing")

        first.manager.isInWindow = false
        await settle()
        running = await serverCount()
        XCTAssertEqual(running, 2, "the second window still uses it")
        second.manager.isInWindow = false
        try await waitUntil("one server to stop") { await self.serverCount() == 1 }
        XCTAssertNil(ProjectServices.existing(at: first.folder.path))

        // A window that comes back uses what the project's other window uses.
        first.manager.isInWindow = true
        XCTAssertTrue(ProjectServices.existing(at: first.folder.path) === first.manager.project)
        second.manager.isInWindow = true
        XCTAssertTrue(first.history === second.history)
        _ = try await beta.history.canonicalSessionClient().listSessions(limit: 1)
    }

    func testQuittingWithBothWindowsOpenKeepsBothChats() async throws {
        for name in ["alpha", "beta"] {
            let pane = try await open(name)
            try await chat("Kept in \(name)", in: pane)
        }
        let sessions = panes.map(\.manager.representedSessionID)
        for pane in panes { close(pane) }
        panes = []
        await ProjectSessionServer.shared.stopAll()

        let alpha = try await open("alpha")
        let beta = try await open("beta")
        for (pane, name) in [(alpha, "alpha"), (beta, "beta")] {
            XCTAssertEqual(pane.history.conversations.count, 1)
            try await waitUntil("the messages of \(name)") { pane.questions == ["Kept in \(name)"] }
        }
        XCTAssertEqual([alpha, beta].map(\.manager.representedSessionID), sessions)
    }

    // MARK: - Deleting and renaming

    /// The app says that deleting removes the history, so it must not depend on
    /// the retention setting, which can keep everything for good.
    func testDeletingAChatRemovesItsMessagesAtOnce() async throws {
        let alpha = try await open("alpha")
        // 0 is the setting's "Keep forever".
        _ = try await NativeHistoryRetention.setRetentionDays(0, projectRoot: alpha.manager.projectRoot)
        try await chat("A private question", in: alpha)
        XCTAssertEqual(try sessions(holding: "A private question", in: alpha).count, 1)
        alpha.panel.closeChat(try XCTUnwrap(alpha.manager.savedChatID))
        try await waitUntil("the chat to go") { alpha.history.conversations.isEmpty }
        await settle(1)
        XCTAssertEqual(try sessions(holding: "A private question", in: alpha), [])
        XCTAssertTrue(alpha.questions.isEmpty)
        XCTAssertNil(alpha.history.failedChange)
    }

    func testDeletingAChatDuringItsTurnLeavesNothingBehind() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let alpha = try await open("alpha")
        try await send("First question", in: alpha)
        let chat = try XCTUnwrap(alpha.manager.savedChatID)
        XCTAssertTrue(alpha.manager.startTurn("Second question", images: [], contentBlocks: []))
        try await waitUntil("the turn to start") { alpha.manager.isProcessing }
        alpha.panel.closeChat(chat)
        try await waitUntil("the chat to go") { alpha.history.conversation(id: chat) == nil }
        await settle(3)
        for question in ["First question", "Second question"] {
            XCTAssertEqual(try sessions(holding: question, in: alpha), [], question)
        }
    }

    func testASlowDeletionLeavesTheChatThePersonMovedToAlone() async throws {
        let alpha = try await open("alpha")
        try await chat("Delete me", in: alpha)
        let old = try XCTUnwrap(alpha.manager.savedChatID)
        try await chat("Keep me", in: alpha)
        let kept = try XCTUnwrap(alpha.manager.savedChatID)
        alpha.panel.switchToChat(old)
        try await waitUntil("the old chat on screen") { alpha.questions == ["Delete me"] }

        holdServer(of: alpha.history)
        alpha.panel.closeChat(old)
        alpha.panel.switchToChat(kept)
        try await waitUntil("the kept chat on screen") { alpha.questions == ["Keep me"] }
        alpha.composer.draft.text = "Half a sentence"
        alpha.composer.images = [Data([1])]
        await settle()
        XCTAssertNotNil(alpha.history.conversation(id: old), "the deletion must still be waiting")
        holdsServer = false
        try await waitUntil("the chat to go") { alpha.history.conversation(id: old) == nil }
        await settle(1)
        XCTAssertEqual(alpha.questions, ["Keep me"])
        XCTAssertEqual(alpha.history.activeConversationId, kept)
        XCTAssertEqual(alpha.composer.draft.text, "Half a sentence")
        XCTAssertEqual(alpha.composer.images, [Data([1])])

        alpha.panel.closeChat(kept)
        try await waitUntil("the open chat to go") { alpha.history.conversation(id: kept) == nil }
        await settle()
        XCTAssertEqual(alpha.composer.draft.text, "", "the open chat takes its draft with it")
        XCTAssertTrue(alpha.composer.images.isEmpty)
        XCTAssertTrue(alpha.questions.isEmpty)
    }

    func testDeletingAChatStopsItsTurnInASidePane() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let alpha = try await open("alpha")
        try await send("Main question", in: alpha)
        let side = alpha.panel.makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        XCTAssertTrue(side.startTurn("Side one", images: [], contentBlocks: []))
        try await waitUntil("the side turn to end") { !side.isProcessing && !side.admittingTurn }
        let session = try XCTUnwrap(side.representedSessionID)
        await alpha.history.loadConversations()
        let row = try XCTUnwrap(alpha.history.conversations.first { $0.canonicalSessionID == session }?.id)
        XCTAssertTrue(side.startTurn("Side two", images: [], contentBlocks: []))
        try await waitUntil("the side turn to start") { side.isProcessing }

        alpha.panel.closeChat(row)
        XCTAssertTrue(side.isCancelling || !side.isProcessing, "the turn must stop before the store deletes")
        try await waitUntil("the chat to go") { alpha.history.conversation(id: row) == nil }
        await settle(3)
        for question in ["Side one", "Side two"] { XCTAssertEqual(try sessions(holding: question, in: alpha), [], question) }
        XCTAssertTrue(side.entries.isEmpty)
        XCTAssertNil(side.representedSessionID, "the next message starts a new session")
        XCTAssertEqual(alpha.questions, ["Main question"])
    }

    func testAChangeTheStoreRefusesIsSaidAndUndone() async throws {
        let alpha = try await open("alpha")
        try await chat("Keep me", in: alpha)
        let chat = try XCTUnwrap(alpha.manager.savedChatID)
        let title = try XCTUnwrap(alpha.history.conversation(id: chat)?.title)
        let server = alpha.history.sessionServer
        alpha.history.sessionServer = { _ in throw CocoaError(.fileReadUnknown) }

        alpha.panel.closeChat(chat)
        try await waitUntil("the refusal") { alpha.history.failedChange != nil }
        XCTAssertEqual(alpha.history.failedChange?.message, L10n.Sessions.notDeleted(title))
        XCTAssertNotNil(alpha.history.conversation(id: chat))
        XCTAssertEqual(alpha.questions, ["Keep me"], "the chat stays on screen")
        let retry = try XCTUnwrap(alpha.history.failedChange?.retry)

        alpha.history.failedChange = nil
        alpha.history.renameConversation(id: chat, title: "New name")
        try await waitUntil("the refusal") { alpha.history.failedChange != nil }
        XCTAssertEqual(alpha.history.failedChange?.message, L10n.Sessions.notRenamed(title))
        XCTAssertEqual(alpha.history.conversation(id: chat)?.title, title)

        alpha.history.sessionServer = server
        retry()
        try await waitUntil("the chat to go") { alpha.history.conversation(id: chat) == nil }
        XCTAssertTrue(try stored(in: alpha).isEmpty)
    }

    /// The project opens again, with a new list, while the old one's change is on
    /// its way, and then closes. The old change still needs the server.
    func testReopeningAProjectDoesNotCutOffAnEarlierChange() async throws {
        let alpha = try await open("alpha")
        try await chat("Delete me", in: alpha)
        let chat = try XCTUnwrap(alpha.manager.savedChatID)
        holdServer(of: alpha.history)
        let old = alpha.history
        old.deleteConversation(id: chat)
        try await waitUntil("the server") { await self.serverCount() == 1 }
        close(alpha)
        let again = try await open("alpha")
        XCTAssertFalse(again.history === old)
        _ = try await again.history.canonicalSessionClient()
        close(again)
        await settle(1)
        let running = await serverCount()
        XCTAssertEqual(running, 1, "the first window's change still needs it")
        holdsServer = false
        try await waitUntil("the chat to go") { try self.sessions(holding: "Delete me", in: again).isEmpty }
        XCTAssertNil(old.failedChange)
        try await waitUntil("the server to stop") { await self.serverCount() == 0 }
    }

    func testAFolderOpenedThroughALinkRemembersItsChat() async throws {
        let alpha = try await open("alpha")
        try await chat("Older", in: alpha)
        let older = try XCTUnwrap(alpha.manager.representedSessionID)
        try await chat("Newer", in: alpha)
        alpha.history.activeConversationId = alpha.history.conversations.first { $0.canonicalSessionID == older }?.id
        await settle()
        close(alpha)
        panes = []
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: alpha.folder)
        let linked = try await open("link")
        XCTAssertEqual(linked.history.activeCanonicalSessionID(), older)
    }

    // MARK: - Windows

    private func open(_ name: String, isDispatcher: Bool = false) async throws -> Pane {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: folder.path)
        let suite = "TwoProjects-\(UUID().uuidString)"
        let manager = ConversationManager(
            defaults: try XCTUnwrap(TestUserDefaults.suite(suite)), workspaceSideEffectsEnabled: false
        )
        manager.configure(apiKey: "", projectRoot: folder.path)
        manager.isInWindow = true
        await manager.chatHistory.load()
        let composer = ComposerState()
        let store = HarnOrchestratorSidebarStore()
        let view = isDispatcher
            ? AnyView(DispatcherView(conversation: manager, harnSidebarStore: store))
            : AnyView(LLMPanelView(conversation: manager, harnSidebarStore: store, composer: composer))
        let host = NSHostingView(rootView: view.frame(width: 420, height: 760))
        host.frame = CGRect(x: 0, y: 0, width: 420, height: 760)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let pane = Pane(folder: folder, manager: manager, window: window, suite: suite, composer: composer)
        panes.append(pane)
        await settle()
        return pane
    }

    /// Changes wait for the server until `holdsServer` is false.
    private func holdServer(of history: ChatHistoryService) {
        let server = history.sessionServer
        holdsServer = true
        history.sessionServer = { root in
            let client = try await server(root)
            while self.holdsServer { try await Task.sleep(for: .milliseconds(20)) }
            return client
        }
    }

    private func close(_ pane: Pane) {
        pane.window.contentView = nil
        pane.window.close()
        pane.manager.isInWindow = false
        pane.manager.cancelCurrentOperation()
        pane.manager.workspaceRuntime.retire()
        UserDefaults.standard.removePersistentDomain(forName: pane.suite)
    }

    /// A stored chat, opened in the pane. No agent runs, so this works in CI.
    @discardableResult
    private func chat(_ question: String, in pane: Pane) async throws -> UUID {
        let session = try await StoredChats.add(question, reply: Self.reply, to: pane.folder)
        await pane.history.loadConversations()
        let row = try XCTUnwrap(pane.history.conversations.first { $0.canonicalSessionID == session }?.id)
        pane.panel.switchToChat(row)
        try await waitUntil("\(question) on screen") { pane.questions == [question] }
        XCTAssertEqual(pane.manager.representedSessionID, session)
        return row
    }

    /// Sends a message that a real agent answers from a script.
    private func send(_ prompt: String, in pane: Pane) async throws {
        let settings = TestbenchRunSettingsStore.shared
        settings.configure(projectRoot: pane.manager.projectRoot)
        settings.setMockFixturePath(root.appendingPathComponent("reply.jsonl").path)
        settings.setMode(.mock)
        XCTAssertTrue(pane.manager.startTurn(prompt, images: [], contentBlocks: []))
        try await waitUntil("the turn to end") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        XCTAssertTrue(pane.manager.entries.last { $0.kind == .assistantText }?.text.contains(Self.reply) == true, prompt)
        await settle(1)
    }

    private func settle(_ seconds: TimeInterval = 0.4) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            for pane in panes { pane.window.contentView?.layoutSubtreeIfNeeded() }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ label: String, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while try await !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(label)")
                throw CancellationError()
            }
            await settle(0.02)
        }
    }

    // MARK: - Stores

    private func serverCount() async -> Int {
        let running = await ProjectSessionServer.shared.processIDs
        return running.keys.count { $0.hasPrefix(ProjectServices.key(root.path)) }
    }

    private func savedQuestions(_ pane: Pane) -> [String] {
        let chat = pane.history.activeConversationId.flatMap { pane.history.conversation(id: $0) }
        return chat?.messages.filter { $0.kind == "user" }.map(\.text) ?? []
    }

    private func stored(in pane: Pane) throws -> [HarnCanonicalSession] {
        try HarnCanonicalSessionStore(projectRoot: pane.folder).listSessions()
    }

    private func assertStored(_ text: String, in pane: Pane, notIn other: Pane, line: UInt = #line) throws {
        XCTAssertEqual(try sessions(holding: text, in: pane).count, 1, text, line: line)
        XCTAssertEqual(try sessions(holding: text, in: other), [], text, line: line)
    }

    private func sessions(holding text: String, in pane: Pane) throws -> [String] {
        try sessions("SELECT DISTINCT session_id FROM session_events WHERE instr(payload_json, '\(text)') > 0", in: pane)
    }

    private func sessions(_ sql: String, in pane: Pane) throws -> [String] {
        var database: OpaquePointer?
        let path = HarnCanonicalSessionStore(projectRoot: pane.folder).databaseURL.path
        XCTAssertEqual(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        // Harn may be writing to it.
        sqlite3_busy_timeout(database, 5_000)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { ids.append(String(cString: sqlite3_column_text(statement, 0))) }
        return ids
    }
}

// MARK: - The dispatcher

/// Its pane does not follow the selection, so what it shows after a deletion is
/// its own path.
extension TwoProjectsTests {
    func testTheDispatcherShowsTheNextChatAfterADeletion() async throws {
        let pane = try await open("alpha", isDispatcher: true)
        let (_, other) = try await deleteTheOpenChat(in: pane)
        try await waitUntil("the other chat") { pane.questions == ["Keep me"] }
        XCTAssertEqual(pane.manager.savedChatID, other)
        XCTAssertEqual(pane.manager.representedSessionID, pane.history.conversation(id: other)?.canonicalSessionID)

        pane.history.deleteConversation(id: other)
        try await waitUntil("the last chat to go") { pane.history.conversations.isEmpty }
        // Long enough for anything the pane still runs for the chat to end.
        await settle(6)
        XCTAssertTrue(pane.manager.entries.isEmpty)
        XCTAssertNil(pane.manager.representedSessionID)
        XCTAssertEqual(try stored(in: pane).map(\.id), [], "a deleted chat must not come back")
    }

    func testTheDispatchersNextMessageAfterADeletionGoesToTheChatItShows() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha", isDispatcher: true)
        let (deleted, other) = try await deleteTheOpenChat(in: pane)
        try await waitUntil("the other chat") { pane.questions == ["Keep me"] }
        let session = try XCTUnwrap(pane.history.conversation(id: other)?.canonicalSessionID)
        XCTAssertNotEqual(session, deleted)
        try await send("And then", in: pane)
        XCTAssertEqual(pane.questions, ["Keep me", "And then"])
        XCTAssertEqual(try sessions(holding: "And then", in: pane), [session])
    }

    private func deleteTheOpenChat(in pane: Pane) async throws -> (deletedSession: String, other: UUID) {
        let other = try await dispatcherChat("Keep me", in: pane)
        let open = try await dispatcherChat("Delete me", in: pane)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        pane.history.deleteConversation(id: open)
        try await waitUntil("the chat to go") { pane.history.conversation(id: open) == nil }
        return (session, other)
    }

    private func dispatcherChat(_ question: String, in pane: Pane) async throws -> UUID {
        let session = try await StoredChats.add(question, reply: Self.reply, to: pane.folder)
        await pane.history.loadConversations()
        let row = try XCTUnwrap(pane.history.conversations.first { $0.canonicalSessionID == session }?.id)
        DispatcherConversationController.restore(conversation: pane.manager, chatHistory: pane.history, id: row)
        try await waitUntil("\(question) on screen") { pane.questions == [question] }
        return row
    }
}

// MARK: - Nothing brings a deleted chat back

/// A pane that lets go of a chat must not run anything for it: a run creates
/// the session it is given.
extension TwoProjectsTests {
    func testAChatDeletedFromTheMainPaneStaysDeleted() async throws {
        let pane = try await open("alpha")
        try await deleteChats(in: pane) { question in
            try await self.chat(question, in: pane)
            return pane.manager
        }
    }

    func testAChatDeletedFromTheDispatcherStaysDeleted() async throws {
        let pane = try await open("alpha", isDispatcher: true)
        try await deleteChats(in: pane) { question in
            _ = try await self.dispatcherChat(question, in: pane)
            return pane.manager
        }
    }

    func testAChatDeletedFromASidePaneStaysDeleted() async throws {
        let pane = try await open("alpha")
        let side = pane.panel.makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        try await deleteChats(in: pane) { question in
            side.representedSessionID = try await StoredChats.add(question, reply: Self.reply, to: pane.folder)
            await pane.history.loadConversations()
            return side
        }
    }

    func testClearingTheProjectsHistoryLeavesNoChatBehind() async throws {
        let pane = try await open("alpha")
        let side = pane.panel.makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        try await chat("In the main pane", in: pane)
        try await setGoal(in: pane.manager)
        side.representedSessionID = try await StoredChats.add("In the side pane", reply: Self.reply, to: pane.folder)
        await pane.history.loadConversations()
        try await setGoal(in: side)
        let sessions = try [pane.manager, side].map { try XCTUnwrap($0.representedSessionID) }

        _ = try await pane.history.forgetProjectHistory(projectRoot: pane.folder.path)
        pane.manager.clearConversation()
        XCTAssertNil(side.representedSessionID)
        try await assertGone(sessions, from: pane)
    }

    func testClearingTheHistoryStopsATurnInAnotherPane() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        try await send("Main question", in: pane)
        let side = pane.panel.makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        XCTAssertTrue(side.startTurn("Side question", images: [], contentBlocks: []))
        try await waitUntil("the side turn to reach the store") {
            (try? self.sessions(holding: "Side question", in: pane))?.isEmpty == false
        }
        XCTAssertTrue(side.isProcessing, "the history must be cleared during the turn")
        side.handleGoalCommand("/goal set Ship it")
        XCTAssertFalse(side.deferredSessionGoalCommands.isEmpty, "the command must wait for the turn")

        _ = try await pane.history.forgetProjectHistory(projectRoot: pane.folder.path)
        XCTAssertFalse(side.isProcessing)
        XCTAssertTrue(side.entries.isEmpty)
        XCTAssertTrue(side.deferredSessionGoalCommands.isEmpty)
        await settle(6)
        XCTAssertEqual(try stored(in: pane).map(\.id), [], "nothing may be written back")
        XCTAssertEqual(try sessions("SELECT DISTINCT session_id FROM session_events", in: pane), [])
    }

    func testClearingTheHistoryStopsATurnInTheMainPane() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        try await send("First question", in: pane)
        XCTAssertTrue(pane.manager.startTurn("Second question", images: [], contentBlocks: []))
        try await waitUntil("the turn to reach the store") {
            (try? self.sessions(holding: "Second question", in: pane))?.isEmpty == false
        }
        XCTAssertTrue(pane.manager.isProcessing, "the history must be cleared during the turn")

        _ = try await pane.history.forgetProjectHistory(projectRoot: pane.folder.path)
        XCTAssertFalse(pane.manager.isProcessing)
        XCTAssertTrue(pane.manager.entries.isEmpty)
        await settle(6)
        XCTAssertEqual(try stored(in: pane).map(\.id), [], "nothing may be written back")
        XCTAssertEqual(try sessions("SELECT DISTINCT session_id FROM session_events", in: pane), [])
    }

    func testLeavingAChatKeepsItsGoal() async throws {
        let pane = try await open("alpha")
        let first = try await chat("With a goal", in: pane)
        try await setGoal(in: pane.manager)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        let events = "SELECT event_id FROM session_events WHERE session_id = '\(session)'"
        let before = try sessions(events, in: pane)

        try await chat("Another", in: pane)
        await settle(4)
        XCTAssertNil(pane.manager.activeSessionGoal, "the other chat has none")
        pane.panel.newChat()
        await settle(4)
        XCTAssertEqual(try sessions(events, in: pane), before, "leaving a chat writes nothing to it")

        pane.panel.switchToChat(first)
        try await waitUntil("the goal") { pane.manager.activeSessionGoal?.objective == "Ship it" }
        pane.manager.handleGoalCommand("/goal clear")
        try await waitUntil("the goal to go") { pane.manager.activeSessionGoal == nil }
    }

    /// What a deleted chat was written back as: a cleared goal and no message.
    func testAChatWithOnlyAClearedGoalIsNotListed() async throws {
        let pane = try await open("alpha")
        try await chat("A real chat", in: pane)
        let real = try XCTUnwrap(pane.manager.representedSessionID)
        let side = pane.panel.makeBlankPane(index: 2).conversation
        defer { side.workspaceRuntime.retire() }
        let empty = UUID().uuidString.lowercased()
        side.representedSessionID = empty
        try await setGoal(in: side)
        XCTAssertEqual(try Set(stored(in: pane).map(\.id)), [real, empty], "a goal is something the person wrote")

        side.handleGoalCommand("/goal clear")
        try await waitUntil("the goal to go") { side.activeSessionGoal == nil }
        XCTAssertEqual(try stored(in: pane).map(\.id), [real])
        XCTAssertEqual(try sessions("SELECT id FROM sessions WHERE id = '\(empty)'", in: pane), [empty], "hidden, not deleted")

        try await pane.history.canonicalSessionClient().updateCanonicalSession(sessionID: empty, title: "My name", titlePinned: true)
        XCTAssertEqual(try Set(stored(in: pane).map(\.id)), [real, empty], "nor is a chat with a name hidden")
    }

    /// One chat without a goal and one with, because clearing a goal writes.
    private func deleteChats(in pane: Pane, open: (String) async throws -> ConversationManager) async throws {
        var deleted: [String] = []
        for question in ["No goal", "With a goal"] {
            let manager = try await open(question)
            let session = try XCTUnwrap(manager.representedSessionID)
            if question == "With a goal" {
                try await setGoal(in: manager)
                XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [session], "the goal is this chat's")
            }
            let row = try XCTUnwrap(pane.history.conversations.first { $0.canonicalSessionID == session }?.id)
            pane.history.deleteConversation(id: row)
            try await waitUntil("the chat to go") { pane.history.conversation(id: row) == nil }
            XCTAssertNil(manager.activeSessionGoal)
            XCTAssertNotEqual(manager.representedSessionID, session)
            deleted.append(session)
        }
        try await assertGone(deleted, from: pane)
    }

    private func setGoal(in manager: ConversationManager, to goal: String = "Ship it") async throws {
        manager.handleGoalCommand("/goal set \(goal)")
        try await waitUntil("the goal") { manager.activeSessionGoal?.objective == goal }
    }

    private func assertGone(_ deleted: [String], from pane: Pane) async throws {
        // Long enough for anything a pane still runs for a chat to end.
        await settle(6)
        let stored = try Set(sessions("SELECT id FROM sessions", in: pane))
        XCTAssertEqual(stored.intersection(deleted), [], "a deleted chat must not come back")
        await pane.history.loadConversations()
        let listed = Set(pane.history.conversations.compactMap(\.canonicalSessionID))
        XCTAssertEqual(listed.intersection(deleted), [], "nor show in the list")
    }
}

// MARK: - A goal belongs to its chat

extension TwoProjectsTests {
    /// The person types a goal while a reply arrives and leaves the chat. Harn
    /// writes the goal when the turn ends, and the pane shows another chat then.
    func testAGoalHeldDuringAReplyGoesToTheChatItWasTypedIn() async throws {
        for opensNewChat in [false, true] {
            let pane = try await open("set-\(opensNewChat)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let session = try XCTUnwrap(pane.manager.representedSessionID)
            holdGoal("/goal set Ship it", in: pane)
            if opensNewChat { pane.panel.newChat() } else { pane.panel.switchToChat(other) }
            try await waitUntil("the goal to be written") { try self.sessions(holding: "Ship it", in: pane) != [] }
            await settle(3)
            XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [session])
            XCTAssertNil(pane.manager.activeSessionGoal)
            XCTAssertEqual(lateLines(in: pane), [], "the answer is for the other chat")
            XCTAssertNotEqual(pane.manager.sessionGoalTurnInput().id, session)
            try await assertGoal(nil, in: pane)

            pane.panel.switchToChat(first)
            try await assertGoal("Ship it", in: pane)
            XCTAssertEqual(pane.manager.sessionGoalTurnInput().id, session)
        }
    }

    func testAGoalClearedDuringAReplyIsClearedInItsOwnChatOnly() async throws {
        for opensNewChat in [false, true] {
            let pane = try await open("clear-\(opensNewChat)")
            let other = try await chat("The other chat", in: pane)
            try await setGoal(in: pane.manager, to: "Keep this")
            let first = try await chat("The first chat", in: pane)
            try await setGoal(in: pane.manager)
            holdGoal("/goal clear", in: pane)
            if opensNewChat { pane.panel.newChat() } else { pane.panel.switchToChat(other) }
            await settle(3)
            if opensNewChat { pane.panel.switchToChat(other) }
            try await assertGoal("Keep this", in: pane)
            pane.panel.switchToChat(first)
            try await assertGoal(nil, in: pane)
        }
    }

    /// Both windows show one project, so they share its list and its selection.
    func testATurnTakesItsGoalFromItsOwnWindowsChat() async throws {
        let first = try await open("alpha")
        let second = try await open("alpha")
        XCTAssertTrue(first.history === second.history)
        first.panel.newChat()
        await settle()
        // The turn has begun and has no session yet.
        first.manager.ensureSavedConversation()
        let own = try XCTUnwrap(first.manager.savedConversationID)
        first.manager.runtimeState.activeExecutionState = .localStarting
        first.manager.isProcessing = true
        second.panel.newChat()
        await settle()
        try await setGoal(in: second.manager, to: "For the other window")

        XCTAssertNotEqual(first.history.activeConversationId, own)
        let input = first.manager.sessionGoalTurnInput()
        XCTAssertEqual(input.id, own.uuidString)
        let answer = await ConversationManager.runSessionGoal(
            projectRoot: first.folder.path, args: ["show"], sessionID: input.id
        )
        XCTAssertFalse(answer?.contains("For the other window") ?? true, answer ?? "no answer")
    }

    func testALateGoalIsNotShownInAnotherChat() async throws {
        for deletes in [true, false] {
            let pane = try await open("late-\(deletes)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            try await setGoal(in: pane.manager)
            let run = pane.manager.sessionGoalRun
            holdsGoal = true
            var asked = 0
            pane.manager.sessionGoalRun = { root, args, session in
                asked += 1
                let answer = await run(root, args, session)
                while self.holdsGoal { try? await Task.sleep(for: .milliseconds(20)) }
                return answer
            }
            pane.manager.refreshSessionGoalBanner()
            pane.manager.handleGoalCommand("/goal show")
            try await waitUntil("the questions") { asked == 2 }
            await settle(2)
            // Only the answers asked for before count from here on.
            pane.manager.sessionGoalRun = { _, _, _ in nil }
            if deletes {
                pane.history.deleteConversation(id: first)
                try await waitUntil("the chat to go") { pane.history.conversation(id: first) == nil }
            } else {
                pane.panel.switchToChat(other)
            }
            holdsGoal = false
            await settle(1)
            XCTAssertNil(pane.manager.activeSessionGoal)
            XCTAssertEqual(lateLines(in: pane), [], "the answer is for the other chat")
        }
    }

    /// What the app added to the chat on screen. Its stored reply is from the app too.
    private func lateLines(in pane: Pane) -> [String] {
        pane.manager.entries.filter { $0.origin == .system && $0.text != Self.reply }.map(\.text)
    }

    /// Harn has not written the goal yet when its chat is deleted.
    func testAGoalStillBeingWrittenDoesNotBringADeletedChatBack() async throws {
        for leavesFirst in [false, true] {
            let pane = try await open("write-\(leavesFirst)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let session = try XCTUnwrap(pane.manager.representedSessionID)
            let run = pane.manager.sessionGoalRun
            holdsGoal = true
            pane.manager.sessionGoalRun = { root, args, id in
                while self.holdsGoal, args.first == "set" { try? await Task.sleep(for: .milliseconds(20)) }
                return await run(root, args, id)
            }
            pane.manager.handleGoalCommand("/goal set Ship it")
            await settle()
            if leavesFirst { pane.panel.switchToChat(other) }
            pane.history.deleteConversation(id: first)
            await settle(2)
            holdsGoal = false
            try await waitUntil("the chat to go") { pane.history.conversation(id: first) == nil }
            try await assertGone([session], from: pane)
            XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [])
        }
    }

    /// The same with a real turn, which the switch stops while it holds the session.
    func testAGoalHeldDuringARealTurnIsSavedWhenThePersonSwitches() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let other = try await chat("The other chat", in: pane)
        let otherSession = try XCTUnwrap(pane.manager.representedSessionID)
        try await send("The first chat", in: pane)
        pane.panel.newChat()
        await settle()
        try await send("The second chat", in: pane)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        let second = try XCTUnwrap(pane.manager.savedChatID)
        XCTAssertTrue(pane.manager.startTurn("Go on", images: [], contentBlocks: []))
        try await waitUntil("the turn to reach the store") { try self.sessions(holding: "Go on", in: pane) == [session] }
        XCTAssertTrue(pane.manager.canSteerActiveRun, "the switch must come during the turn")
        pane.manager.handleGoalCommand("/goal set Ship it")
        XCTAssertFalse(pane.manager.deferredSessionGoalCommands.isEmpty, "the command must wait for the turn")
        pane.panel.switchToChat(other)
        await settle(6)
        XCTAssertFalse(try sessions(holding: "Ship it", in: pane).contains(otherSession))
        try await assertGoal(nil, in: pane)
        pane.panel.switchToChat(second)
        try await assertGoal("Ship it", in: pane)
    }

    /// Types a goal command while a turn holds the chat's session.
    private func holdGoal(_ command: String, in pane: Pane) {
        pane.manager.runtimeState.activeExecutionState = .local
        pane.manager.isProcessing = true
        // Without a running agent the same words cannot also steer one.
        pane.manager.handleGoalCommand(command)
        XCTAssertFalse(pane.manager.deferredSessionGoalCommands.isEmpty, "the command must wait for the turn")
    }

    /// What Harn has stored for the chat on screen, and what the pane shows.
    private func assertGoal(_ goal: String?, in pane: Pane, line: UInt = #line) async throws {
        let id = pane.manager.sessionGoalIdentifier(createIfNeeded: false)
        let answer = await ConversationManager.runSessionGoal(projectRoot: pane.folder.path, args: ["show"], sessionID: id)
        for text in ["Ship it", "Keep this"] {
            XCTAssertEqual(answer?.contains(text), text == goal, "\(text): \(answer ?? "no answer")", line: line)
        }
        pane.manager.refreshSessionGoalBanner()
        await settle(2)
        XCTAssertEqual(pane.manager.activeSessionGoal?.objective, goal, line: line)
    }
}
