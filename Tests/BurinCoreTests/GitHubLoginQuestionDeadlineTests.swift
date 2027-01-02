import Foundation
import XCTest
@testable import BurinCore

/// Opening a chat has a time limit. The question about the GitHub login comes up
/// while it opens, and a person has no time limit.
final class GitHubLoginQuestionDeadlineTests: XCTestCase {
    @MainActor
    func testTheLimitForOpeningAChatWaitsForThePersonsAnswer() async throws {
        let (turn, files, clock) = try makeFixture(afterTheAnswer: "open")
        defer { clock.close(); turn.bridge.close() }
        let asked = expectation(description: "the person is asked")
        let answer = AsyncStream<Void>.makeStream()
        turn.bridge.onRequest = { _ in
            asked.fulfill()
            for await _ in answer.stream { break }
            return .string("Allow")
        }
        let task = Task { try await turn.run(request(files)) }
        await fulfillment(of: [asked], timeout: 10)

        for _ in 0..<3 {
            XCTAssertEqual(clock.expireRequest("session/new"), 1)
            turn.bridge.serialQueue.sync {}
        }
        XCTAssertTrue(turn.bridge.isRunning)

        answer.continuation.finish()
        let receipt = try await task.value
        XCTAssertTrue(receipt.completedNaturally)
    }

    /// The control: once the person has answered, a chat that does not open
    /// gets one full limit and then fails as before.
    @MainActor
    func testTheLimitCountsAgainFromTheAnswer() async throws {
        let (turn, files, clock) = try makeFixture(afterTheAnswer: "then-hang")
        defer { clock.close(); turn.bridge.close() }
        turn.bridge.onRequest = { _ in .string("Allow") }
        let task = Task { try await turn.run(request(files)) }
        let answered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? readFakeHarnLog(in: files.log))?.contains { $0["result"] as? String == "Allow" } == true
        }, object: nil)
        await fulfillment(of: [answered], timeout: 10)

        XCTAssertEqual(clock.expireRequest("session/new"), 1)
        turn.bridge.serialQueue.sync {}
        XCTAssertTrue(turn.bridge.isRunning)
        XCTAssertEqual(clock.timeouts(for: .request("session/new")), [1, 1])

        XCTAssertEqual(clock.expireRequest("session/new"), 1)
        do {
            _ = try await task.value
            XCTFail("a chat that never opened ran")
        } catch {
            XCTAssertTrue("\(error)".contains("session/new"), "\(error)")
        }
        _ = await turn.bridge.waitForExit(timeout: 5)
        XCTAssertFalse(turn.bridge.isRunning)
    }

    private func request(_ files: FakeHarnFiles) -> HarnAgentTurn.Request {
        .init(pipelinePath: files.pipeline.path, task: "hello", projectRoot: files.directory.path)
    }

    @MainActor
    private func makeFixture(
        afterTheAnswer: String
    ) throws -> (HarnAgentTurn, FakeHarnFiles, ManualHarnDeadlineClock) {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-login-question-")
        let clock = ManualHarnDeadlineClock()
        let config = HarnVMConfig(
            timeoutSeconds: 1, turnLifetime: .interactive, launchArgumentsPrefix: [files.script.path],
            extraEnvironment: [
                "BURIN_FAKE_HARN_LOG": files.log.path,
                "BURIN_FAKE_HARN_LOGIN_QUESTION": afterTheAnswer
            ]
        )
        let turn = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: config,
                                 keepsRuntimeAlive: true, deadlineClock: clock.clock)
        return (turn, files, clock)
    }
}
