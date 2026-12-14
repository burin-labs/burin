import XCTest
@testable import BurinCore

/// Tests for the shadow-run action (issue #276 acceptance criterion 4).
/// We swap in a stub executor so the runner can be exercised without
/// spawning the bundled `harn` binary.
final class CrystallizationShadowRunnerTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    private var versionBumpBundle: String {
        (fixturesRoot as NSString).appendingPathComponent("version-bump")
    }

    func testParsesPassFromHarnSummary() {
        let stdout = """
        Some preamble line
        Shadow replay: bundle=/tmp/x candidate_id=abc compared=5 pass=true
        """
        let parsed = CrystallizationShadowRunner.parse(stdout: stdout, exitCode: 0)
        XCTAssertTrue(parsed.passed)
        XCTAssertEqual(parsed.comparedTraces, 5)
    }

    func testParsesFailFromHarnSummary() {
        let stdout = "Shadow replay: bundle=/tmp/x candidate_id=abc compared=3 pass=false\n"
        let parsed = CrystallizationShadowRunner.parse(stdout: stdout, exitCode: 1)
        XCTAssertFalse(parsed.passed)
        XCTAssertEqual(parsed.comparedTraces, 3)
    }

    func testFallsBackToExitCodeWhenSummaryMissing() {
        let parsed = CrystallizationShadowRunner.parse(stdout: "", exitCode: 0)
        XCTAssertTrue(parsed.passed)
        XCTAssertEqual(parsed.comparedTraces, 0)
    }

    func testRunShadowSurfacesParsedResult() async throws {
        let executor = StubShadowExecutor(result: CrystallizationShadowProcessResult(
            stdout: "Shadow replay: bundle=/tmp/x candidate_id=abc compared=4 pass=true\n",
            stderr: "",
            exitCode: 0
        ))
        let runner = CrystallizationShadowRunner(executor: executor)
        let execution = try await runner.runShadow(bundleDirectory: versionBumpBundle)
        XCTAssertTrue(execution.passed)
        XCTAssertEqual(execution.comparedTraces, 4)
        XCTAssertEqual(execution.exitCode, 0)
    }

    func testRunShadowReportsLaunchFailure() async throws {
        let executor = ThrowingShadowExecutor()
        let runner = CrystallizationShadowRunner(executor: executor)
        do {
            _ = try await runner.runShadow(bundleDirectory: versionBumpBundle)
            XCTFail("expected throw")
        } catch CrystallizationShadowRunnerError.launchFailed {
            // expected
        }
    }

    func testRunShadowRejectsMissingBundleDirectory() async throws {
        let runner = CrystallizationShadowRunner(executor: StubShadowExecutor(
            result: CrystallizationShadowProcessResult(stdout: "", stderr: "", exitCode: 0)
        ))
        do {
            _ = try await runner.runShadow(bundleDirectory: "/nonexistent/bundle/path")
            XCTFail("expected throw")
        } catch CrystallizationShadowRunnerError.bundleDirectoryMissing {
            // expected
        }
    }
}

private struct StubShadowExecutor: CrystallizationShadowExecuting {
    let result: CrystallizationShadowProcessResult
    func runShadow(bundleDirectory: String) async throws -> CrystallizationShadowProcessResult {
        result
    }
}

private struct ThrowingShadowExecutor: CrystallizationShadowExecuting {
    func runShadow(bundleDirectory: String) async throws -> CrystallizationShadowProcessResult {
        throw CrystallizationShadowRunnerError.launchFailed("stub failure")
    }
}
