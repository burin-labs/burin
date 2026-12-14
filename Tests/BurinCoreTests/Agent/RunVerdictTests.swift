import XCTest
@testable import BurinCore

final class RunVerdictTests: XCTestCase {
    private func verdict(_ data: [String: Any]) throws -> RunVerdict {
        let output = try XCTUnwrap(ACPValue(jsonObject: ["text": "Do not create test files.", "data": data]))
        return try XCTUnwrap(RunVerdict(rawOutput: output))
    }

    private func outcome(_ status: String, exit: Int?) -> [String: Any] {
        var value: [String: Any] = ["command_status": status, "command": "python3 -m pytest"]
        if let exit { value["exit_code"] = exit }
        return value
    }

    func testZeroTestsIsUnverifiedNotPassed() throws {
        let zero: [String: Any] = [
            "total": 0, "passed": 0, "failed": 0, "errors": 0, "status": "did_not_run", "execution": "zero"
        ]
        let result = try verdict(["run_outcome": outcome("failed", exit: 5), "test_outcome": zero])
        XCTAssertEqual(result.kind, .unverified)
        XCTAssertEqual(result.command, "python3 -m pytest")
        XCTAssertFalse(result.headline.contains("Do not"))
    }

    func testUnprovenExecutionIsUnverifiedWithoutClaimingZeroTests() throws {
        let tests: [String: Any] = [
            "total": 0, "passed": 0, "failed": 0, "errors": 0, "status": "passed", "execution": "unproven"
        ]
        let result = try verdict(["run_outcome": outcome("succeeded", exit: 0), "test_outcome": tests])
        XCTAssertEqual(result.kind, .unverified)
        XCTAssertFalse(result.headline.contains("No tests ran"))
        XCTAssertTrue(result.headline.contains("couldn't prove"))
    }

    func testFailedTestsAreFailed() throws {
        let tests: [String: Any] = [
            "total": 3, "passed": 2, "failed": 1, "errors": 0, "status": "failed", "execution": "executed"
        ]
        let result = try verdict(["run_outcome": outcome("failed", exit: 1), "test_outcome": tests])
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(result.headline.contains("1"))
    }

    func testExecutedPassIsVerifiedAndUnavailableVerifierIsNot() throws {
        let tests: [String: Any] = [
            "total": 3, "passed": 3, "failed": 0, "errors": 0, "status": "passed", "execution": "executed"
        ]
        XCTAssertEqual(try verdict(["run_outcome": outcome("succeeded", exit: 0), "test_outcome": tests]).kind, .verified)
        let unavailable = try verdict(["run_outcome": outcome("succeeded", exit: 0), "verifier_unavailable": "no command"])
        XCTAssertEqual(unavailable.kind, .unverified)
    }

    func testRunningCommandHasNoVerdictYet() throws {
        let output = try XCTUnwrap(ACPValue(jsonObject: ["data": ["run_outcome": outcome("running", exit: nil)]]))
        XCTAssertNil(RunVerdict(rawOutput: output))
    }

    func testResultWithoutTypedOutcomeHasNoVerdict() throws {
        let output = try XCTUnwrap(ACPValue(jsonObject: ["text": "ok"]))
        XCTAssertNil(RunVerdict(rawOutput: output))
    }
}
