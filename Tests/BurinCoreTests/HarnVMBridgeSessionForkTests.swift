import Foundation
import XCTest
import CollaborationEngine
@testable import BurinCore

final class HarnVMBridgeSessionForkTests: XCTestCase {
    private struct Fixture {
        let bridge: HarnVMBridge
        let root: URL
        let log: URL
    }

    private func fixture(refusal: String? = nil, checkpointTracking: Bool = false, refuseRestore: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-fork-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("requests.jsonl")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/harn-parent-fork.py")
        var environment = ["BURIN_FAKE_HARN_LOG": log.path]
        if let refusal { environment["BURIN_FAKE_FORK_REFUSAL"] = refusal }
        if checkpointTracking { environment["BURIN_FAKE_CHECKPOINT_TRACKING"] = "1" }
        if refuseRestore { environment["BURIN_FAKE_RESTORE_REFUSAL"] = "1" }
        let bridge = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 10, launchArgumentsPrefix: [script.path],
            extraEnvironment: environment, sessionEnvironmentPolicy: .isolated
        ))
        addTeardownBlock { bridge.cancel() }
        return Fixture(bridge: bridge, root: root, log: log)
    }

    private func requests(_ log: URL) throws -> [ACPValue] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(ACPValue.self, from: Data($0.utf8))
        }
    }

    func testResumeLoadsTheSelectedSessionWithoutForkingOrReplayingHistory() async throws {
        let fixture = try fixture()
        let notifications = MutexBox(initialState: [String]())
        fixture.bridge.onNotification = { _, params in
            notifications.withLock { $0.append(contentsOf: HarnVMBridge.notificationSessionIds(params)) }
        }
        try await fixture.bridge.start(
            pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
            task: "continue selected branch", projectRoot: fixture.root.path,
            sessionStart: .resume("parent-session")
        )
        fixture.bridge.cancel()
        _ = await fixture.bridge.waitForExit(timeout: 5)
        let calls = try requests(fixture.log)
        let methods = calls.compactMap { $0["method"]?.stringValue }
        let load = try XCTUnwrap(calls.first { $0["method"]?.stringValue == "session/load" })
        let prompt = try XCTUnwrap(calls.first { $0["method"]?.stringValue == "session/prompt" })
        XCTAssertEqual(load["params"]?["sessionId"]?.stringValue, "parent-session")
        XCTAssertEqual(prompt["params"]?["sessionId"]?.stringValue, "parent-session")
        XCTAssertNotNil(load["params"]?["environmentPolicy"])
        XCTAssertEqual(fixture.bridge.sessionId, "parent-session")
        XCTAssertFalse(methods.contains("session/new"))
        XCTAssertFalse(methods.contains("session/fork"))
        XCTAssertFalse(notifications.withLock { $0 }.contains("parent-session"))
        XCTAssertTrue(notifications.withLock { $0 }.contains("other-session"), "the notification path must be reached")
    }

    /// Each IDE turn is a new session, so every load must opt in, and a load
    /// that does not confirm tracking must not be asked to restore files.
    func testCheckpointLoadOptsInAndAMissingConfirmationSendsNothingFurther() async throws {
        for tracking in [false, true] {
            let fixture = try fixture(checkpointTracking: tracking)
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.root.path)
            let outcome = try await fixture.bridge.runWorkspaceCheckpoint(
                .plan(boundaryId: "message-1"), sessionId: "parent-session",
                pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
                projectRoot: fixture.root.path, agentMode: nil
            )
            fixture.bridge.cancel()
            _ = await fixture.bridge.waitForExit(timeout: 5)
            let calls = try requests(fixture.log)
            let load = try XCTUnwrap(calls.first { $0["method"]?.stringValue == "session/load" })
            XCTAssertEqual(load["params"]?["workspaceCheckpoint"]?.boolValue, true)
            XCTAssertFalse(calls.contains { $0["method"]?.stringValue == "session/prompt" })
            let checkpoint = calls.first { $0["method"]?.stringValue == "session/workspace_checkpoint" }
            if tracking {
                XCTAssertEqual(checkpoint?["params"]?["action"]?.stringValue, "plan")
                XCTAssertEqual(checkpoint?["params"]?["boundaryId"]?.stringValue, "message-1")
                XCTAssertEqual(outcome, .planned(HarnWorkspaceCheckpointPlan(
                    boundaryId: "message-1",
                    entries: [.init(path: "src/lib.rs", action: .restore),
                              .init(path: "notes.md", action: .refuse, reason: "changed outside this session")],
                    irreversible: [.init(callId: "tc_9", invocation: 3, sideEffect: .network)]
                )))
            } else {
                XCTAssertNil(checkpoint, "an unconfirmed load must not be asked about files")
                guard case .unavailable(let unavailable) = outcome else { return XCTFail("\(outcome)") }
                XCTAssertEqual(unavailable.reason, .trackingNotConfirmed)
            }
        }
    }

    private static let approvedPlan = HarnWorkspaceCheckpointPlan(
        boundaryId: "message-1",
        entries: [.init(path: "src/lib.rs", action: .restore),
                  .init(path: "notes.md", action: .refuse, reason: "changed outside this session")],
        irreversible: [.init(callId: "tc_9", invocation: 3, sideEffect: .network)]
    )

    private func rewind(
        _ fixture: Fixture, approved: HarnWorkspaceCheckpointPlan = approvedPlan, opens: Bool
    ) async throws -> (HarnRewindOutcome, [ACPValue]) {
        let request = HarnRewindRequest(
            fork: .init(sourceSessionId: "parent-session", selection: .beforeSourceEvent("selected-source")),
            restore: .init(boundaryId: "message-1", approved: approved)
        )
        let outcome = try await fixture.bridge.runRewind(
            request, pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
            projectRoot: fixture.root.path, agentMode: nil, openFork: { _ in opens }
        )
        fixture.bridge.cancel()
        _ = await fixture.bridge.waitForExit(timeout: 5)
        return (outcome, try requests(fixture.log))
    }

    private func restores(_ calls: [ACPValue]) -> [String] {
        calls.filter {
            $0["method"]?.stringValue == "session/workspace_checkpoint" && $0["params"]?["action"]?.stringValue == "restore"
        }.compactMap { $0["params"]?["sessionId"]?.stringValue }
    }

    /// Files change only after the fork is open, and a changed plan forks nothing.
    func testRewindRestoresOnlyAfterTheForkOpensAndAStalePlanForksNothing() async throws {
        let (stale, staleCalls) = try await rewind(
            try fixture(checkpointTracking: true),
            approved: .init(boundaryId: "message-1", entries: [], irreversible: []), opens: true
        )
        guard case .planChanged(.planned) = stale else { return XCTFail("\(stale)") }
        XCTAssertFalse(staleCalls.contains { $0["method"]?.stringValue == "session/fork" })

        let (unopened, unopenedCalls) = try await rewind(try fixture(checkpointTracking: true), opens: false)
        XCTAssertEqual(unopened, .notOpened(forkSessionId: "child-session"))
        XCTAssertEqual(restores(unopenedCalls), [], "no file may change while the person is still on the parent")

        let (rewound, rewoundCalls) = try await rewind(try fixture(checkpointTracking: true), opens: true)
        guard case .rewound("child-session", true, .restored) = rewound else { return XCTFail("\(rewound)") }
        XCTAssertEqual(restores(rewoundCalls), ["child-session"], "an inheriting fork is restored, not its parent")
    }

    /// A restore that fails once the fork exists keeps the fork and says files may be partly restored.
    func testFailedRestoreAfterTheForkKeepsTheFork() async throws {
        let (outcome, _) = try await rewind(try fixture(checkpointTracking: true, refuseRestore: true), opens: true)
        guard case .rewound("child-session", true, .unavailable(let failure)) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(failure.reason, .restoreInterrupted)
    }

    func testResumeRefusalNeverCreatesAnEmptyReplacementOrPrompts() async throws {
        let fixture = try fixture(refusal: "session/load")
        do {
            try await fixture.bridge.start(
                pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
                task: "continue", projectRoot: fixture.root.path, sessionStart: .resume("parent-session")
            )
            XCTFail("a refused durable branch must fail closed")
        } catch HarnVMError.rpcError(let code, _, _) {
            XCTAssertEqual(code, -32602)
        }
        _ = await fixture.bridge.waitForExit(timeout: 5)
        let methods = try requests(fixture.log).compactMap { $0["method"]?.stringValue }
        XCTAssertTrue(methods.contains("session/load"))
        XCTAssertFalse(methods.contains("session/new"))
        XCTAssertFalse(methods.contains("session/fork"))
        XCTAssertFalse(methods.contains("session/prompt"))
        XCTAssertNil(fixture.bridge.sessionId)
    }

    func testLoadsParentBeforeForkAndDoesNotReplayItIntoChild() async throws {
        let fixture = try fixture()
        let bridge = fixture.bridge, root = fixture.root, log = fixture.log
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        let notifications = MutexBox(initialState: [String]())
        // Record every notification that arrives, so a parent frame the
        // filter missed shows up here instead of being dropped unseen.
        bridge.onNotification = { _, params in
            let sessions = HarnVMBridge.notificationSessionIds(params).sorted()
            notifications.withLock { $0.append(sessions.isEmpty ? "none" : sessions.joined(separator: ",")) }
        }
        try await bridge.start(
            pipelinePath: root.appendingPathComponent("fixture.harn").path,
            task: "continue", projectRoot: root.path,
            sessionStart: .fork(.init(sourceSessionId: "parent-session", selection: .afterSourceEvent("selected-source"), branchName: "retry"))
        )
        bridge.cancel()
        _ = await bridge.waitForExit(timeout: 5)
        let calls = try requests(log)
        let lifecycle = calls.filter {
            ["session/load", "harn.session_history.boundaries", "session/fork", "session/new", "session/prompt"].contains($0["method"]?.stringValue ?? "")
        }
        XCTAssertEqual(lifecycle.compactMap { $0["method"]?.stringValue }, ["session/load", "harn.session_history.boundaries", "session/fork", "session/prompt"])
        guard lifecycle.count == 4 else { return }
        XCTAssertEqual(lifecycle[0]["params"]?["sessionId"]?.stringValue, "parent-session")
        XCTAssertEqual(lifecycle[0]["params"]?["cwd"]?.stringValue, root.path)
        XCTAssertEqual(lifecycle[2]["params"]?["sessionId"]?.stringValue, "parent-session")
        XCTAssertNil(lifecycle[2]["params"]?["keepFirst"])
        XCTAssertEqual(lifecycle[2]["params"]?["canonicalBoundary"]?["event_id"]?.intValue, 19)
        XCTAssertEqual(lifecycle[2]["params"]?["canonicalBoundary"]?["record_hash"]?.stringValue, "selected-record")
        XCTAssertEqual(lifecycle[2]["params"]?["branch_name"]?.stringValue, "retry")
        // Load and fork carry the one launch policy: the isolated config plus
        // the machine's required inference ceiling, and nothing else.
        let policy = lifecycle[0]["params"]?["environmentPolicy"]
        XCTAssertEqual(lifecycle[2]["params"]?["environmentPolicy"], policy)
        XCTAssertEqual(policy?["kind"]?.stringValue, "granted")
        XCTAssertEqual(
            policy?["grants"]?.arrayValue?.compactMap { $0["name"]?.stringValue }, ["burin-inference-boundary"]
        )
        XCTAssertEqual(bridge.sessionId, "child-session")
        XCTAssertEqual(
            notifications.withLock { $0 }, ["other-session", "child-session", "child-session"],
            "parent replay is suppressed in every envelope; other-session and child events still arrive"
        )
    }

    func testLoadAndForkRefusalsNeverStartAnEmptySessionOrPrompt() async throws {
        for method in ["session/load", "harn.session_history.boundaries", "session/fork"] {
            let fixture = try fixture(refusal: method)
            let bridge = fixture.bridge, root = fixture.root, log = fixture.log
            do {
                try await bridge.start(
                    pipelinePath: root.appendingPathComponent("fixture.harn").path,
                    task: "continue", projectRoot: root.path,
                    sessionStart: .fork(.init(sourceSessionId: "parent-session", selection: .afterSourceEvent("selected-source")))
                )
                XCTFail("\(method) refusal must propagate")
            } catch HarnVMError.rpcError(let code, let message, _) {
                XCTAssertEqual(code, -32602)
                XCTAssertEqual(message, method + " refused")
            }
            _ = await bridge.waitForExit(timeout: 5)
            let methods = try requests(log).compactMap { $0["method"]?.stringValue }
            XCTAssertFalse(methods.contains("session/new"))
            XCTAssertFalse(methods.contains("session/prompt"))
            if method == "session/load" { XCTAssertFalse(methods.contains("session/fork")) }
            XCTAssertNil(bridge.sessionId)
        }
    }

    func testForkBeforeAcknowledgedSourceUsesItsSavedPredecessor() async throws {
        let fixture = try fixture()
        try await fixture.bridge.start(
            pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
            task: "continue before selected turn", projectRoot: fixture.root.path,
            sessionStart: .fork(.init(sourceSessionId: "parent-session", selection: .beforeSourceEvent("selected-source")))
        )
        fixture.bridge.cancel()
        _ = await fixture.bridge.waitForExit(timeout: 5)
        let calls = try requests(fixture.log)
        let fork = try XCTUnwrap(calls.first { $0["method"]?.stringValue == "session/fork" })
        XCTAssertEqual(fork["params"]?["canonicalBoundary"]?["event_id"]?.intValue, 11)
        XCTAssertEqual(fork["params"]?["canonicalBoundary"]?["record_hash"]?.stringValue, "before-record")
        XCTAssertEqual(fixture.bridge.sessionId, "child-session")
        XCTAssertTrue(calls.contains { $0["method"]?.stringValue == "session/prompt" })
        XCTAssertFalse(calls.contains { $0["method"]?.stringValue == "session/new" })
    }

    func testUnacknowledgedSourceNeverForksOrStartsAnEmptySession() async throws {
        try await assertUnacknowledgedSourceRefused(.afterSourceEvent("unknown-source"))
        try await assertUnacknowledgedSourceRefused(.beforeSourceEvent("unknown-source"))
    }

    private func assertUnacknowledgedSourceRefused(_ selection: HarnSessionForkSelection) async throws {
        let fixture = try fixture()
        do {
            try await fixture.bridge.start(
                pipelinePath: fixture.root.appendingPathComponent("fixture.harn").path,
                task: "continue", projectRoot: fixture.root.path,
                sessionStart: .fork(.init(sourceSessionId: "parent-session", selection: selection))
            )
            XCTFail("an unacknowledged source must be refused")
        } catch HarnSessionForkError.unacknowledgedSelection {}
        _ = await fixture.bridge.waitForExit(timeout: 5)
        let methods = try requests(fixture.log).compactMap { $0["method"]?.stringValue }
        XCTAssertTrue(methods.contains("harn.session_history.boundaries"))
        XCTAssertFalse(methods.contains("session/fork"))
        XCTAssertFalse(methods.contains("session/new"))
        XCTAssertFalse(methods.contains("session/prompt"))
        XCTAssertNil(fixture.bridge.sessionId)
    }
}
