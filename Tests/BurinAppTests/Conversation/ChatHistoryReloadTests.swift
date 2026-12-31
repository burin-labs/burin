import AcceptanceSupport
import AppKit
import BurinCore
import SwiftUI
import XCTest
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
        XCTAssertEqual(history.activeCanonicalSessionID(), manager.representedSessionID, label, line: line)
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
        {"id":"reply","scope":"agent.main","consume":"once","match":"*","text":"\(Self.reply)\\n\\n##DONE##"}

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
