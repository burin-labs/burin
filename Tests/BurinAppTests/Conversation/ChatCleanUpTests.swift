import AcceptanceSupport
@testable import BurinCore
import Foundation
import XCTest
@testable import BurinApp

/// Old chats are removed in the background, after the list is on screen.
@MainActor
final class ChatCleanUpTests: XCTestCase {
    private struct SweeperState {
        var keeps: [[String]] = []
        var ended = 0
        var finishes = false
        var outcome = NativeHistoryRetentionReceipt.Outcome.swept
    }

    /// A clean-up the test ends, like a program that runs until it is told to stop.
    private final class Sweeper: Sendable {
        let state = MutexBox(initialState: SweeperState())
        var runs: Int { state.withLock { $0.keeps.count } }
        var ended: Int { state.withLock { $0.ended } }
        func finish(_ outcome: NativeHistoryRetentionReceipt.Outcome = .swept) {
            state.withLock { $0.finishes = true; $0.outcome = outcome }
        }

        func sweep(_ root: String, _ keep: [String]) async throws -> NativeHistoryRetentionReceipt {
            state.withLock { $0.keeps.append(keep) }
            while !state.withLock({ $0.finishes }) {
                do { try await Task.sleep(for: .milliseconds(5)) } catch {
                    state.withLock { $0.ended += 1 }
                    throw error
                }
            }
            return NativeHistoryRetentionReceipt(
                schemaVersion: 1, outcome: state.withLock { $0.outcome }, projectRoot: root, retentionDays: 30, summary: "", errors: []
            )
        }
    }

    private let sweeper = Sweeper()
    private let stored = MutexBox<[HarnCanonicalSession]>(initialState: [])
    private var history: ChatHistoryService!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "ChatCleanUp-\(UUID().uuidString)"
        stored.withLock { $0 = ["new", "old", "older"].map(Self.session) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite).path
        history = ChatHistoryService(
            projectRoot: root, canonicalSessionLoader: { [stored] _ in stored.withLock { $0 } },
            retentionSweeper: { [sweeper] in try await sweeper.sweep($0, $1) }
        )
        history.defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
    }

    override func tearDown() async throws {
        history?.cleanUp?.stop()
        history = nil
        if !suite.isEmpty { TestUserDefaults.deleteSuite(named: suite) }
        try await super.tearDown()
    }

    func testTheListIsThereBeforeTheCleanUpEnds() async {
        await history.load()
        XCTAssertEqual(history.listState, .loaded)
        XCTAssertEqual(history.conversations.compactMap(\.canonicalSessionID), ["new", "old", "older"])
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
        XCTAssertEqual(sweeper.state.withLock { $0.keeps }, [["new"]], "the chat on screen could be removed")
        XCTAssertTrue(cleanUp.isRunning)
    }

    func testTwoWindowsShareOneCleanUp() async {
        let history = history!
        let first = Task { await history.load() }
        let second = Task { await history.load() }
        _ = await (first.value, second.value)
        sweeper.finish(.nothingToDo)
        await TestWait.until("the clean-up to end") { sweeper.runs > 0 && !cleanUp.isRunning }
        await history.load()
        XCTAssertEqual(sweeper.runs, 1)
    }

    func testRemovedChatsLeaveTheList() async {
        await history.load()
        let open = history.activeConversationId
        let begun = history.conversations.count
        stored.withLock { $0.removeLast() }
        sweeper.finish()
        await TestWait.until("the removed chat to go") { history.conversations.count == begun - 1 }
        XCTAssertEqual(history.conversations.compactMap(\.canonicalSessionID), ["new", "old"])
        XCTAssertEqual(history.activeConversationId, open)
    }

    func testOpeningAnOldChatEndsTheCleanUpAndKeepsTheChat() async throws {
        await history.load()
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
        cleanUp.quietTime = .milliseconds(50)
        let old = try XCTUnwrap(history.conversations.first { $0.canonicalSessionID == "old" })
        history.activeConversationId = old.id
        await TestWait.until("the clean-up to end") { sweeper.ended == 1 }
        await TestWait.until("the next clean-up") { sweeper.runs == 2 }
        XCTAssertEqual(sweeper.state.withLock { $0.keeps.last }, ["new", "old"])
        XCTAssertEqual(history.activeConversationId, old.id)
    }

    func testBeginningAChatEndsTheCleanUp() async {
        await history.load()
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
        let begun = history.createConversation()
        await TestWait.until("the clean-up to end") { sweeper.ended == 1 }
        await TestWait.until("the list after it") { !cleanUp.isRunning }
        XCTAssertEqual(history.activeConversationId, begun)
        XCTAssertNotNil(history.conversation(id: begun))
    }

    func testAMessageSentBeforeTheListIsNotDisturbed() async {
        cleanUp.quietTime = .milliseconds(300)
        await cleanUp.makeWay()
        await history.load()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sweeper.runs, 0, "it took the store while a reply was opening it")
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
    }

    func testWhatNeedsTheStoreWaitsUntilTheCleanUpHasLetGo() async {
        await history.load()
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
        await cleanUp.makeWay()
        XCTAssertEqual(sweeper.ended, 1)
        XCTAssertFalse(cleanUp.isRunning)
    }

    func testTheChatOnScreenWaitsOnlySoLong() async {
        await history.load()
        await TestWait.until("the clean-up") { sweeper.runs == 1 }
        await cleanUp.finish(within: .milliseconds(50))
        XCTAssertEqual(sweeper.ended, 1)
        XCTAssertFalse(cleanUp.isRunning)
    }

    func testARefusedCleanUpGetsAnotherChance() async {
        sweeper.finish(.blocked)
        cleanUp.quietTime = .milliseconds(50)
        await history.load()
        await TestWait.until("three tries") { sweeper.runs == 3 }
        sweeper.finish(.nothingToDo)
        await TestWait.until("the last try") { !cleanUp.isRunning }
        let tries = sweeper.runs
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThanOrEqual(sweeper.runs, tries + 1, "it went on after it was done")
    }

    func testAnotherTryWaitsUntilTheStoreIsLeftAlone() async {
        sweeper.finish(.blocked)
        cleanUp.quietTime = .milliseconds(600)
        await history.load()
        await TestWait.until("the first try") { sweeper.runs == 1 && !cleanUp.isRunning }
        for _ in 0..<10 {
            await cleanUp.makeWay()
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(sweeper.runs, 1, "it ran while the store was in use")
        await TestWait.until("the next try") { sweeper.runs > 1 }
    }

    private var cleanUp: ChatCleanUp { history.cleanUp! }

    private static func session(_ id: String) -> HarnCanonicalSession {
        HarnCanonicalSession(
            id: id, title: id, cwd: nil, model: nil, sessionType: nil, projectScope: nil, parentSessionID: nil,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), status: "closed",
            eventCount: 1, lastEventID: nil, inputTokens: 0, outputTokens: 0, costUSDMicros: 0
        )
    }
}
