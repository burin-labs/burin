import Foundation
import XCTest
import BurinCore
@testable import BurinApp

final class PRMonitorPipelineInvocationTests: XCTestCase {
    func testMissingRepositoryFailsWithoutInvokingPipeline() async {
        var didInvoke = false

        let outcome = await PRMonitorPipelineInvocation.run(
            projectRoot: "/tmp/project",
            repository: "",
            prNumber: 827,
            invoke: { _, _, _, _ in
                didInvoke = true
                return .success(Data())
            }
        )

        assertOutcome(outcome, equals: .failed("No GitHub repository detected."))
        XCTAssertFalse(didInvoke)
    }

    func testBlockedStatusReturnsBlockedOutcome() async {
        let outcome = await PRMonitorPipelineInvocation.run(
            projectRoot: "/tmp/project",
            repository: "example-org/example-repo",
            prNumber: 827,
            invoke: { pipeline, projectRoot, input, timeout in
                XCTAssertEqual(pipeline, "pr/monitor")
                XCTAssertEqual(projectRoot, "/tmp/project")
                XCTAssertEqual(input["pr_number"]?.asInt, 827)
                XCTAssertEqual(input["repository"]?.asString, "example-org/example-repo")
                XCTAssertEqual(input["output_format"]?.asString, "json")
                XCTAssertEqual(timeout, 300)
                return .success(Data(#"{"status":"blocked"}"#.utf8))
            }
        )

        assertOutcome(outcome, equals: .blocked("PR monitor blocked."))
    }

    func testPipelineErrorPayloadReturnsFailedOutcome() async {
        let outcome = await PRMonitorPipelineInvocation.run(
            projectRoot: "/tmp/project",
            repository: "example-org/example-repo",
            prNumber: 827,
            invoke: { _, _, _, _ in
                .success(Data(#"{"status":"failed","error":"missing token"}"#.utf8))
            }
        )

        assertOutcome(outcome, equals: .failed("missing token"))
    }

    private func assertOutcome(
        _ actual: PRMonitorPipelineInvocation.Outcome,
        equals expected: PRMonitorPipelineInvocation.Outcome,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch (actual, expected) {
        case let (.succeeded(actualValue), .succeeded(expectedValue)),
             let (.blocked(actualValue), .blocked(expectedValue)),
             let (.failed(actualValue), .failed(expectedValue)):
            XCTAssertEqual(actualValue, expectedValue, file: file, line: line)
        default:
            XCTFail("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
