import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class AgentFollowStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AgentFollowStateTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testFreshDefaultsDisableFollowAndPreferOpenInEditor() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)

        XCTAssertFalse(state.isFollowing)
        XCTAssertTrue(state.autoOpen)
        XCTAssertNil(defaults.object(forKey: AgentFollowState.followDefaultsKey))
        XCTAssertNil(defaults.object(forKey: AgentFollowState.autoOpenDefaultsKey))
    }

    func testPersistedFollowAndAutoOpenCombinationsRoundTrip() {
        defaults.set(true, forKey: AgentFollowState.followDefaultsKey)
        defaults.set(false, forKey: AgentFollowState.autoOpenDefaultsKey)

        let restored = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        XCTAssertTrue(restored.isFollowing)
        XCTAssertFalse(restored.autoOpen)

        restored.isFollowing = false
        restored.autoOpen = true

        let again = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        XCTAssertFalse(again.isFollowing)
        XCTAssertTrue(again.autoOpen)
        XCTAssertEqual(defaults.bool(forKey: AgentFollowState.followDefaultsKey), false)
        XCTAssertEqual(defaults.bool(forKey: AgentFollowState.autoOpenDefaultsKey), true)
    }

    func testFollowingWithoutAutoOpenTracksBreadcrumbsWithoutOpeningEditor() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        state.isFollowing = true
        state.autoOpen = false

        let openedPaths = MutexBox<[String]>(initialState: [])
        let awarenessPaths = MutexBox<[String]>(initialState: [])
        let openObserver = NotificationCenter.default.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { note in
            if let path = note.userInfo?["filePath"] as? String {
                openedPaths.withLock { $0.append(path) }
            }
        }
        let awarenessObserver = NotificationCenter.default.addObserver(
            forName: .agentCursorPresence,
            object: nil,
            queue: nil
        ) { note in
            if let path = note.userInfo?["filePath"] as? String {
                awarenessPaths.withLock { $0.append(path) }
            }
        }
        defer {
            NotificationCenter.default.removeObserver(openObserver)
            NotificationCenter.default.removeObserver(awarenessObserver)
        }

        XCTAssertTrue(state.ingest(toolCall: makeReadToolCall(id: "read-1", path: "Sources/App.swift", line: 12)))

        XCTAssertEqual(state.currentObservation?.displayPath, "Sources/App.swift")
        XCTAssertEqual(state.breadcrumbs.map(\.displayPath), ["Sources/App.swift"])
        XCTAssertEqual(awarenessPaths.withLock { $0 }, ["/repo/Sources/App.swift"])
        XCTAssertTrue(openedPaths.withLock { $0.isEmpty })
    }

    func testFollowingWithAutoOpenOpensEditorOnActiveObservation() {
        let conversation = ConversationManager(defaults: defaults)
        let state = AgentFollowState(projectRoot: "/repo", conversation: conversation, defaults: defaults)
        state.isFollowing = true
        state.autoOpen = true

        let openExpectation = expectation(forNotification: .openFileInEditor, object: nil) { note in
            (note.userInfo?["filePath"] as? String) == "/repo/Sources/App.swift"
                && (note.userInfo?["source"] as? String) == "agent_follow"
                && (note.userInfo?["line"] as? Int) == 42
        }
        let awarenessExpectation = expectation(forNotification: .agentCursorPresence, object: nil) { note in
            (note.userInfo?["filePath"] as? String) == "/repo/Sources/App.swift"
        }

        XCTAssertTrue(state.ingest(toolCall: makeReadToolCall(id: "read-1", path: "Sources/App.swift", line: 42)))

        wait(for: [openExpectation, awarenessExpectation], timeout: 1.0)
        XCTAssertEqual(state.currentObservation?.line, 42)
    }

    func testNotFollowingStillRecordsObservationWithoutAwarenessOrOpen() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        XCTAssertFalse(state.isFollowing)

        let sideEffects = MutexBox(initialState: 0)
        let openObserver = NotificationCenter.default.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { _ in sideEffects.withLock { $0 += 1 } }
        let awarenessObserver = NotificationCenter.default.addObserver(
            forName: .agentCursorPresence,
            object: nil,
            queue: nil
        ) { _ in sideEffects.withLock { $0 += 1 } }
        defer {
            NotificationCenter.default.removeObserver(openObserver)
            NotificationCenter.default.removeObserver(awarenessObserver)
        }

        XCTAssertTrue(state.ingest(toolCall: makeReadToolCall(id: "read-1", path: "Sources/App.swift")))

        XCTAssertEqual(state.currentObservation?.displayPath, "Sources/App.swift")
        XCTAssertEqual(sideEffects.withLock { $0 }, 0)
    }

    func testReadToolRecordsCurrentLocationAndBreadcrumbs() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        let toolCall = makeReadToolCall(id: "read-1", path: "Sources/App.swift", line: 42, column: 7)

        XCTAssertTrue(state.ingest(toolCall: toolCall))

        XCTAssertEqual(state.currentObservation?.filePath, "/repo/Sources/App.swift")
        XCTAssertEqual(state.currentObservation?.displayPath, "Sources/App.swift")
        XCTAssertEqual(state.currentObservation?.line, 42)
        XCTAssertEqual(state.currentObservation?.column, 7)
        XCTAssertEqual(state.breadcrumbs.map(\.displayPath), ["Sources/App.swift"])
    }

    func testBreadcrumbsDedupeAndCapMostRecentFiles() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)

        for index in 0..<10 {
            _ = state.ingest(toolCall: makeReadToolCall(id: "read-\(index)", path: "File\(index).swift"))
        }
        _ = state.ingest(toolCall: makeReadToolCall(id: "read-repeat", path: "File5.swift"))

        XCTAssertEqual(state.breadcrumbs.count, AgentFollowState.maxBreadcrumbs)
        XCTAssertEqual(state.breadcrumbs.first?.displayPath, "File5.swift")
        XCTAssertEqual(Set(state.breadcrumbs.map(\.displayPath)).count, state.breadcrumbs.count)
        XCTAssertFalse(state.breadcrumbs.contains { $0.displayPath == "File0.swift" })
    }

    func testIgnoresNonPathArgumentsAndRecordsSelectionRange() {
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        let search = ToolCallEntry(
            id: "search-1",
            name: "search",
            kind: .search,
            lifecycle: .executing,
            rawInput: .object(["query": .string("secret_token")])
        )
        let edit = ToolCallEntry(
            id: "edit-1",
            name: "edit",
            kind: .edit,
            lifecycle: .executing,
            rawInput: .object([
                "file": .string("Sources/Editor.swift"),
                "range": .object([
                    "startLine": .int(12),
                    "endLine": .int(16)
                ])
            ])
        )

        XCTAssertFalse(state.ingest(toolCall: search))
        XCTAssertTrue(state.ingest(toolCall: edit))

        XCTAssertEqual(state.currentObservation?.selection, 12...16)
        XCTAssertEqual(state.breadcrumbs.map(\.displayPath), ["Sources/Editor.swift"])
    }

    func testTranscriptSubscriptionHandlesUpdatesAndClear() async throws {
        let store = TranscriptStore()
        let state = AgentFollowState(projectRoot: "/repo", defaults: defaults)
        state.attach(to: store)

        store.apply(.beginToolCall(
            toolCallId: "look-1",
            name: "look",
            kind: .read,
            lifecycle: .parsing,
            startedAt: Date()
        ))
        store.apply(.updateToolCall(
            toolCallId: "look-1",
            patch: ToolCallPatch(rawInput: .object(["path": .string("README.md")]))
        ))

        try await waitUntil { state.currentObservation?.displayPath == "README.md" }
        store.apply(.clear)
        try await waitUntil { state.breadcrumbs.isEmpty }
    }

    private func makeReadToolCall(
        id: String,
        path: String,
        line: Int? = nil,
        column: Int? = nil
    ) -> ToolCallEntry {
        var object: [String: ACPValue] = ["path": .string(path)]
        if let line {
            object["line"] = .int(line)
        }
        if let column {
            object["column"] = .int(column)
        }
        return ToolCallEntry(
            id: id,
            name: "read",
            kind: .read,
            lifecycle: .executing,
            rawInput: .object(object)
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        predicate: @escaping @MainActor () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < timeoutNanoseconds {
            if predicate() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for predicate")
    }
}
