import XCTest
@testable import BurinCore

final class HarnInvocationUsageTests: XCTestCase {
    func testUnreadableBaselineAndMissingIdentityStayUnavailable() async {
        let output = MutexBox(initialState: HarnRunSessionViewProcessResult(stdout: "", stderr: "unreadable", exitCode: 1))
        let loader = HarnRunSessionViewLoader(binaryResolver: { _ in "/fixture" }, commandRunner: { _, _, _, _, _ in
            output.withLock { $0 }
        })
        let settlement = HarnInvocationUsage(projectRoot: "/fixture", loader: loader)
        await settlement.prepare(sessionID: "resumed", sessionStart: .resume("resumed"))
        output.withLock { $0 = projection(executionID: "new-invocation") }
        await settlement.settle(sessionID: "resumed")
        XCTAssertNil(settlement.measurement, "an unreadable baseline cannot establish invocation ownership")

        settlement.beginAttempt()
        await settlement.prepare(sessionID: "new", sessionStart: .new)
        output.withLock { $0 = projection(executionID: nil) }
        await settlement.settle(sessionID: "new")
        XCTAssertNil(settlement.measurement, "usage without a canonical invocation is unavailable")
    }

    func testSelectedForkBaselineAndActualSessionIdentityOwnTheMeasurement() async throws {
        let output = MutexBox(initialState: projection(executionID: "selected-child-invocation"))
        let queried = MutexBox(initialState: [String]())
        let loader = HarnRunSessionViewLoader(binaryResolver: { _ in "/fixture" }, commandRunner: { _, args, _, _, _ in
            queried.withLock { $0.append(args[3]) }
            return output.withLock { $0 }
        })
        let settlement = HarnInvocationUsage(projectRoot: "/fixture", loader: loader)
        await settlement.prepare(sessionID: "child", sessionStart: .fork(.init(sourceSessionId: "parent", selection: .beginning)))
        await settlement.settle(sessionID: "child")
        XCTAssertNil(settlement.measurement, "an inherited fork boundary is not a new invocation")
        XCTAssertEqual(queried.withLock { $0 }, ["child", "child"])

        output.withLock { $0 = projection(executionID: "new-invocation") }
        await settlement.settle(sessionID: "other-session")
        XCTAssertNil(settlement.measurement, "a different acknowledged session cannot supply this attempt's usage")
        await settlement.settle(sessionID: "child")
        let measurement = try XCTUnwrap(settlement.measurement)
        XCTAssertEqual(measurement.executionID, "new-invocation")
        XCTAssertEqual(measurement.usage.costUsd, 0, "a reported zero remains a measurement")
        settlement.beginAttempt()
        await settlement.settle(sessionID: "child")
        XCTAssertNil(settlement.measurement, "failure before session admission cannot reuse an earlier attempt's binding")
    }
}

private func projection(executionID: String?) -> HarnRunSessionViewProcessResult {
    let identity = executionID.map { #"{"execution_id":"\#($0)"}"# } ?? "{}"
    return HarnRunSessionViewProcessResult(
        stdout: #"{"schema":"harn.run_view.v1","schema_version":1,"evidence":\#(identity),"usage":{"call_count":1,"input_tokens":3,"cost_usd":0}}"#,
        stderr: "", exitCode: 0
    )
}
