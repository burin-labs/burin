import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
private final class FakeCheckpoints {
    var entries: [HarnWorkspaceCheckpointEntry] = [.init(path: "src/lib.rs", action: .restore)]
    var calls: [String] = []
    var requests: [HarnRewindRequest] = []
    var opened: [Bool] = []
    var switched: UUID?
}

@MainActor
final class TurnRewindTests: XCTestCase {
    private var suiteName: String!
    private var projectRoot: URL!
    private var project: ProjectServices!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "TurnRewindTests-\(UUID().uuidString)"
        projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-turn-rewind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        project = .at(projectRoot.path)
        await project.chatHistory.load()
    }

    override func tearDown() async throws {
        project = nil
        try? FileManager.default.removeItem(at: projectRoot)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private struct Rewindable {
        let manager: ConversationManager
        let turn: ChatEntry
        let conversationId: UUID
    }

    private func makeRewindable() throws -> Rewindable {
        let service = project.chatHistory
        let conversationId = service.createConversation(title: "Edits")
        try service.bindCanonicalSession("parent-session", to: XCTUnwrap(service.bindingContext(for: conversationId)))
        let manager = ConversationManager(defaults: TestUserDefaults.suite(suiteName)!)
        manager.openProject(projectRoot.path)
        manager.projectRoot = projectRoot.path
        manager.rewindSettingsPath = projectRoot.appendingPathComponent("config.json").path
        manager.savedConversationID = conversationId
        var turn = ChatEntry(kind: .userMessage, text: "edit lib")
        turn.historyAnchor = HarnHistoryAnchor(sessionId: "parent-session", sourceEventId: "source-1")
        turn.callerMessageId = "message-1"
        manager.tree.append(entry: turn, parentId: nil)
        return Rewindable(manager: manager, turn: turn, conversationId: conversationId)
    }

    private func installPlan(_ harn: FakeCheckpoints, on manager: ConversationManager) {
        manager.workspaceCheckpointRunner = { action, sessionId in
            harn.calls.append("plan \(sessionId)")
            guard case .plan(let boundary) = action else { throw TurnRewindError.runtimeMissing }
            return .planned(.init(boundaryId: boundary, entries: harn.entries, irreversible: []))
        }
    }

    /// The approved plan travels with the rewind, a changed plan is shown
    /// again, and a fork that cannot be opened leaves files alone.
    func testRewindCarriesTheApprovedPlanAndAnUnopenedForkChangesNoFiles() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        let harn = FakeCheckpoints()
        installPlan(harn, on: manager)
        manager.turnRewindRunner = { request, openFork in
            harn.requests.append(request)
            if harn.requests.count == 1 {
                harn.entries.append(.init(path: "README.md", action: .delete))
                return .planChanged(.planned(.init(boundaryId: "message-1", entries: harn.entries, irreversible: [])))
            }
            // No local Harn server runs here, so opening the fork is refused.
            harn.opened.append(await openFork("child-session"))
            return .notOpened(forkSessionId: "child-session")
        }

        await manager.prepareTurnRewind(entryId: turn.id)
        let stale = await manager.applyPendingTurnRewind(restoreFiles: true)
        XCTAssertFalse(stale)
        XCTAssertEqual(harn.requests.first?.restore?.approved.entries.map(\.path), ["src/lib.rs"])
        XCTAssertEqual(manager.pendingTurnRewindPreview?.restorableEntries.count, 2, "the updated plan is shown")

        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        XCTAssertFalse(applied)
        XCTAssertEqual(harn.opened, [false])
        XCTAssertEqual(project.chatHistory.activeConversationId, rewindable.conversationId)
        let notice = try XCTUnwrap(manager.entries.last { $0.origin == .system }?.text)
        XCTAssertEqual(notice, "Could not open the rewound conversation. Files were not changed.")
    }

    /// A restore that fails after the fork exists must not claim nothing changed.
    func testInterruptedRestoreSaysFilesMayBePartlyRestored() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        installPlan(FakeCheckpoints(), on: manager)
        manager.turnRewindRunner = { _, _ in
            .rewound(forkSessionId: "child-session", inheritedHistory: true, restore: .unavailable(.init(
                reason: .restoreInterrupted, detail: "The runtime did not respond in time."
            )))
        }

        await manager.prepareTurnRewind(entryId: turn.id)
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        XCTAssertTrue(applied)
        let notice = try XCTUnwrap(manager.entries.last { $0.origin == .system }?.text)
        XCTAssertTrue(notice.hasPrefix("Rewound to before that message."), notice)
        XCTAssertTrue(notice.contains("Restoring files stopped partway (The runtime did not respond in time.)."), notice)
        XCTAssertTrue(notice.contains("Some files may have been restored"), notice)
    }

    /// Switching chats mid-rewind cancels it: the fork is not opened, so no
    /// file is restored, and the newly selected chat stays selected.
    func testSwitchingChatsMidRewindCancelsItAndKeepsTheSelection() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        let harn = FakeCheckpoints()
        installPlan(harn, on: manager)
        manager.turnRewindRunner = { _, openFork in
            harn.switched = self.project.chatHistory.createConversation(title: "Elsewhere")
            harn.opened.append(await openFork("child-session"))
            return .notOpened(forkSessionId: "child-session")
        }

        await manager.prepareTurnRewind(entryId: turn.id)
        let notices = manager.entries.filter { $0.origin == .system }.count
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        let selected = try XCTUnwrap(harn.switched)
        defer { project.chatHistory.deleteConversation(id: selected) }
        XCTAssertFalse(applied)
        XCTAssertEqual(harn.opened, [false], "a fork that is not opened is never restored")
        XCTAssertEqual(project.chatHistory.activeConversationId, selected)
        XCTAssertEqual(manager.entries.filter { $0.origin == .system }.count, notices, "nothing is written into the chosen chat")
    }

    /// A switch after the fork opened cannot recall the restore Harn is already
    /// running, so its result still reaches editors and the chat now on screen.
    func testSwitchingChatsWhileTheRestoreRunsStillReportsItsFiles() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        let harn = FakeCheckpoints()
        installPlan(harn, on: manager)
        manager.turnRewindRunner = { _, _ in
            // The fork is open and its restore is in flight when the person switches.
            harn.switched = self.project.chatHistory.createConversation(title: "Elsewhere")
            return .rewound(forkSessionId: "child-session", inheritedHistory: true, restore: .restored(.init(
                boundaryId: "message-1", restored: [.init(path: "src/lib.rs", action: .restore)]
            )))
        }
        let changedFiles = MutexBox(initialState: [String]())
        let observer = NotificationCenter.default.addObserver(forName: .agentFilesChanged, object: nil, queue: nil) { note in
            changedFiles.withLock { $0 += note.userInfo?["files"] as? [String] ?? [] }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await manager.prepareTurnRewind(entryId: turn.id)
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        let selected = try XCTUnwrap(harn.switched)
        defer { project.chatHistory.deleteConversation(id: selected) }
        XCTAssertTrue(applied)
        XCTAssertEqual(project.chatHistory.activeConversationId, selected, "the chosen chat stays selected")
        XCTAssertEqual(changedFiles.withLock { $0 }, [projectRoot.appendingPathComponent("src/lib.rs").path], "editors reload the restored file")
        let notice = try XCTUnwrap(manager.entries.last { $0.origin == .system }?.text)
        XCTAssertTrue(notice.contains("finished in its own branch after you switched away"), notice)
        XCTAssertTrue(notice.contains("Restored files (1): src/lib.rs."), notice)
    }

    /// Opening another folder while the restore runs must not point editors
    /// at the same relative path in the new folder.
    func testOpeningAnotherFolderWhileTheRestoreRunsReportsTheOriginalFolder() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        installPlan(FakeCheckpoints(), on: manager)
        let otherFolder = projectRoot.appendingPathComponent("other-folder").path
        manager.turnRewindRunner = { _, _ in
            // The restore is in flight in the original folder when another opens.
            manager.projectRoot = otherFolder
            return .rewound(forkSessionId: "child-session", inheritedHistory: true, restore: .restored(.init(
                boundaryId: "message-1", restored: [.init(path: "src/lib.rs", action: .restore)]
            )))
        }
        let changedFiles = MutexBox(initialState: [String]())
        let observer = NotificationCenter.default.addObserver(forName: .agentFilesChanged, object: nil, queue: nil) { note in
            changedFiles.withLock { $0 += note.userInfo?["files"] as? [String] ?? [] }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await manager.prepareTurnRewind(entryId: turn.id)
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        XCTAssertTrue(applied)
        XCTAssertEqual(manager.projectRoot, otherFolder, "the newly opened folder stays open")
        XCTAssertEqual(changedFiles.withLock { $0 }, [projectRoot.appendingPathComponent("src/lib.rs").path], "editors reload the original folder's file")
        let notice = try XCTUnwrap(manager.entries.last { $0.origin == .system }?.text)
        XCTAssertTrue(notice.contains("finished in its own branch after you switched away"), notice)
        XCTAssertTrue(notice.contains("Restored files (1): src/lib.rs."), notice)
    }

    /// "Don't show this again" rewinds straight away next time, but a plan
    /// that would keep a file is still shown before anything changes.
    func testDontShowAgainSkipsThePreviewUnlessAFileWouldBeKept() async throws {
        let rewindable = try makeRewindable()
        let manager = rewindable.manager, turn = rewindable.turn
        defer { project.chatHistory.deleteConversation(id: rewindable.conversationId) }
        let harn = FakeCheckpoints()
        installPlan(harn, on: manager)
        manager.turnRewindRunner = { request, _ in
            harn.requests.append(request)
            return .rewound(forkSessionId: "child-session", inheritedHistory: true, restore: nil)
        }

        await manager.prepareTurnRewind(entryId: turn.id)
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true, dontShowAgain: true)
        XCTAssertTrue(applied)
        XCTAssertEqual(RewindSettings.load(path: manager.rewindSettingsPath).confirmation, .conversationAndFiles)

        await manager.prepareTurnRewind(entryId: turn.id)
        XCTAssertNil(manager.pendingTurnRewindPreview, "the preview is skipped")
        XCTAssertEqual(harn.requests.count, 2)
        XCTAssertEqual(harn.requests.last?.restore?.approved.entries.map(\.path), ["src/lib.rs"])

        harn.entries.append(.init(path: "notes.md", action: .refuse, reason: "changed outside this conversation"))
        await manager.prepareTurnRewind(entryId: turn.id)
        XCTAssertEqual(harn.requests.count, 2, "nothing runs before the person sees the kept file")
        XCTAssertEqual(manager.pendingTurnRewindPreview?.restorableEntries.map(\.path), ["src/lib.rs", "notes.md"])
    }
}
