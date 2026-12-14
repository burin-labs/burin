import Foundation
import XCTest
@testable import BurinCore

final class HarnAgentTurnStopBoundaryTests: XCTestCase {
    @MainActor
    func testStoppedWarmTurnIsReportedBeforeSessionContinuationFinishes() async throws {
        let clock = ManualHarnDeadlineClock()
        let (turn, files) = try makeFixture(cooperativeStop: true, clock: clock)
        defer { clock.close(); turn.bridge.close() }
        let dispatched = expectation(description: "prompt dispatched")
        var stopCount = 0
        let task = Task {
            try await turn.run(.init(
                pipelinePath: files.pipeline.path, task: "stop", projectRoot: files.directory.path,
                onPromptDispatched: { dispatched.fulfill() },
                onStoppedTurn: { stopCount += 1 }
            ))
        }
        await fulfillment(of: [dispatched], timeout: 10)
        turn.cancel()
        let closing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? readJSONRPCRequest(in: files.log, method: "session/close")) != nil
        }, object: nil)
        await fulfillment(of: [closing], timeout: 10)
        XCTAssertEqual(turn.bridge.promptResult?._meta?.harn.terminal?.kind, .userCancelled)
        XCTAssertTrue(turn.bridge.isRunning, "the acknowledged turn ended on a warm process")
        XCTAssertEqual(stopCount, 1, "a stopped prompt must not wait for continuation persistence")
        task.cancel()
        XCTAssertEqual(clock.expireRequest("session/close"), 1, "the close reply is still held")
        _ = try? await task.value
        _ = await turn.bridge.waitForExit(timeout: 5)
        XCTAssertEqual(stopCount, 1, "close failure must not report the stop again")
        XCTAssertFalse(turn.bridge.isRunning)
    }

    @MainActor
    func testStopDuringSessionContinuationReportsOnceBeforeCloseReply() async throws {
        let clock = ManualHarnDeadlineClock()
        let (turn, files) = try makeFixture(cooperativeStop: false, clock: clock)
        defer { clock.close(); turn.bridge.close() }
        let stopped = expectation(description: "stop reported")
        var stopCount = 0
        let task = Task {
            try await turn.run(.init(
                pipelinePath: files.pipeline.path, task: "finish", projectRoot: files.directory.path,
                onStoppedTurn: { stopCount += 1; stopped.fulfill() }
            ))
        }
        let closing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? readJSONRPCRequest(in: files.log, method: "session/close")) != nil
        }, object: nil)
        await fulfillment(of: [closing], timeout: 10)
        XCTAssertEqual(stopCount, 0, "a natural prompt is not a stop")
        task.cancel()
        await fulfillment(of: [stopped], timeout: 10)
        XCTAssertEqual(stopCount, 1)
        XCTAssertTrue(turn.bridge.isRunning)
        XCTAssertEqual(clock.expireRequest("session/close"), 1, "stop notification does not wait for the close reply")
        _ = try? await task.value
        _ = await turn.bridge.waitForExit(timeout: 5)
        XCTAssertEqual(stopCount, 1)
        XCTAssertFalse(turn.bridge.isRunning)
    }

    private func makeFixture(
        cooperativeStop: Bool, clock: ManualHarnDeadlineClock
    ) throws -> (HarnAgentTurn, FakeHarnFiles) {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-stop-close-")
        let barrier = files.directory.appendingPathComponent("ignore-close")
        try Data().write(to: barrier)
        let config = HarnVMConfig(
            launchArgumentsPrefix: [files.script.path],
            extraEnvironment: [
                "BURIN_FAKE_HARN_LOG": files.log.path,
                "BURIN_FAKE_HARN_COOPERATIVE_STOP": cooperativeStop ? "1" : "0",
                "BURIN_FAKE_HARN_CLOSE_BARRIER": barrier.path
            ]
        )
        let turn = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: config,
                                 keepsRuntimeAlive: true, deadlineClock: clock.clock)
        return (turn, files)
    }
}
