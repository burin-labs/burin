import AcceptanceSupport
@testable import BurinCore
import Foundation
import XCTest
@testable import BurinApp

/// Files, editor and terminal wait neither for the saved chats nor for the
/// search for a project's commands, also when neither ever answers.
@MainActor
final class OpeningWithoutChatsTests: XCTestCase {
    /// What Harn or the store would answer, held until the test lets it go.
    private final class Held: Sendable {
        private let state = MutexBox(initialState: (isOpen: false, asked: 0))
        func pass() {
            state.withLock { $0.asked += 1 }
            while !state.withLock({ $0.isOpen }) { usleep(5000) }
        }
        func letGo() { state.withLock { $0.isOpen = true } }
        var isAsked: Bool { state.withLock { $0.asked > 0 } }
    }

    private var window: MountedEditorWindow!
    private var held: [Held] = []
    private var projects: [ProjectServices] = []
    private var folders: [URL] = []

    override func tearDown() async throws {
        held.forEach { $0.letGo() }
        window?.close()
        window = nil
        projects = []
        for folder in folders {
            WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: folder.path))
            try? FileManager.default.removeItem(at: folder)
        }
        try await super.tearDown()
    }

    func testAProjectOpensWhileNothingAnswers() throws {
        let chats = hold()
        try openWindow { _ in chats.pass(); return [Self.session("saved")] }
        TestWait.until("the chats asked for") { chats.isAsked }
        XCTAssertEqual(history.listState, .loading)
        window.open("a.txt")
        XCTAssertNotNil(window.services.documents[window.path("a.txt")])

        chats.letGo()
        TestWait.until("the late answer") { history.listState == .loaded }
        XCTAssertEqual(history.conversations.compactMap(\.canonicalSessionID), ["saved"])
        XCTAssertEqual(history.activeCanonicalSessionID(), "saved")
    }

    func testAProjectOpensWithoutItsChatsAndCanTryAgain() throws {
        let fails = MutexBox(initialState: true)
        try openWindow { _ in
            if fails.withLock({ $0 }) { throw CocoaError(.fileReadCorruptFile) }
            return [Self.session("saved")]
        }
        TestWait.until("the failed answer") { history.listState == .unavailable }
        window.open("a.txt")
        XCTAssertNotNil(window.services.documents[window.path("a.txt")])

        fails.withLock { $0 = false }
        history.loadInBackground()
        TestWait.until("the second answer") { history.listState == .loaded }
        XCTAssertEqual(history.conversations.compactMap(\.canonicalSessionID), ["saved"])
    }

    func testWhatIsTypedMeanwhileKeepsItsOwnChat() throws {
        let chats = hold()
        try openWindow { _ in chats.pass(); return [Self.session("saved")] }
        TestWait.until("the chats asked for") { chats.isAsked }
        NotificationCenter.default.post(name: .focusAIChatInput, object: nil, userInfo: [
            AssistiveCommandUserInfoKey.insertText: "a new question", AssistiveCommandUserInfoKey.appendText: false
        ])
        TestWait.until("a chat of its own") { history.activeConversationId != nil }
        let begun = history.activeConversationId

        chats.letGo()
        TestWait.until("the late answer") { history.listState == .loaded }
        window.settle(0.5)
        XCTAssertEqual(history.activeConversationId, begun, "the list replaced the chat just begun")
        XCTAssertEqual(history.conversations.count, 2)
        XCTAssertTrue(history.conversations.contains { $0.canonicalSessionID == "saved" })
    }

    func testAnAnswerForTheProjectLeftStaysOutOfTheNext() throws {
        // Only the first chats are held. Each held search keeps one of the
        // worker threads, and a Mac with three has none left for the second chats.
        let chats = hold()
        try openWindow(holdsCommands: false) { _ in chats.pass(); return [Self.session("first")] }
        TestWait.until("the first project's chats asked for") { chats.isAsked }
        let first = history
        let second = try folder()
        let next = ProjectServices.at(second.path)
        projects.append(next)
        next.chatHistory.canonicalSessionLoader = { _ in [Self.session("second")] }
        XCTAssertTrue(window.fileSystem.openFolder(at: second.path))
        TestWait.until("the second project's chats") {
            window.services.conversation.openingWorkspace == nil && history !== first && history.listState == .loaded
        }

        chats.letGo()
        window.settle(1)
        XCTAssertTrue(history === next.chatHistory)
        XCTAssertEqual(history.conversations.compactMap(\.canonicalSessionID), ["second"])
        XCTAssertEqual(history.activeCanonicalSessionID(), "second")
    }

    func testTabsOfAProjectLeftBeforeItsChatsComeBack() throws {
        let chats = hold()
        try openWindow(holdsCommands: false) { _ in chats.pass(); return [] }
        TestWait.until("the first project's chats asked for") { chats.isAsked }
        window.open("a.txt")
        let second = try folder()
        let next = ProjectServices.at(second.path)
        projects.append(next)
        next.chatHistory.canonicalSessionLoader = { _ in [] }
        XCTAssertTrue(window.fileSystem.openFolder(at: second.path))
        TestWait.until("the first project's tab to close") { window.services.documents[window.path("a.txt")] == nil }

        XCTAssertTrue(window.fileSystem.openFolder(at: window.directory.path))
        TestWait.until("the first project's tab again") { window.services.documents[window.path("a.txt")] != nil }
        XCTAssertEqual(window.services.selection.path, window.path("a.txt"))
        XCTAssertEqual(history.listState, .loading, "the chats answered, so this proved nothing")
    }

    private var history: ChatHistoryService { window.services.conversation.chatHistory }

    private func hold() -> Held {
        held.append(Held())
        return held[held.count - 1]
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenWithoutChats-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private func openWindow(holdsCommands: Bool = true, chats: @escaping ChatHistoryService.CanonicalSessionLoader) throws {
        let (services, commands) = (EditorServices(), hold())
        if !holdsCommands { commands.letGo() }
        services.detectRunConfigurations = { _ in commands.pass(); return [] }
        window = try MountedEditorWindow(files: ["a.txt": "one"], services: services) { folder in
            let project = ProjectServices.at(folder.path)
            project.chatHistory.canonicalSessionLoader = chats
            projects.append(project)
        }
        TestWait.until("the project to open") {
            let conversation = window.services.conversation
            return conversation.projectRoot == window.directory.path && conversation.openingWorkspace == nil
        }
    }

    private nonisolated static func session(_ id: String) -> HarnCanonicalSession {
        HarnCanonicalSession(
            id: id, title: id, cwd: nil, model: nil, sessionType: nil, projectScope: nil, parentSessionID: nil,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), status: "closed",
            eventCount: 1, lastEventID: nil, inputTokens: 0, outputTokens: 0, costUSDMicros: 0
        )
    }
}
