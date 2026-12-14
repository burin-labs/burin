import XCTest
@testable import BurinCore

final class ReviewBotPreflightTests: XCTestCase {
    func testDisabledConfigSkipsWithoutInvokingPersona() async throws {
        let host = makeHost(stdout: "{\"persona\":\"x\"}")
        let preflight = ReviewBotPreflight(
            host: host,
            config: ReviewBotConfig(enabled: false)
        )
        let outcome = await preflight.run(makeRequest())
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.skipped(reason: .disabledByConfig))
        XCTAssertEqual(outcome.bodyAddendum, "")
        XCTAssertNil(outcome.receipt)
    }

    func testEmptyDiffSkipsWithoutInvokingPersona() async throws {
        let host = makeHost(stdout: "{\"persona\":\"x\"}")
        let preflight = ReviewBotPreflight(host: host, config: ReviewBotConfig())
        let outcome = await preflight.run(makeRequest(diff: "   \n  "))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.skipped(reason: .emptyDiff))
    }

    func testApproveProceedsAndAttachesBody() async throws {
        let receiptJSON = receiptJSON(verdict: "approve", blocking: false)
        let host = makeHost(stdout: receiptJSON)
        let preflight = ReviewBotPreflight(host: host, config: ReviewBotConfig())
        let outcome = await preflight.run(makeRequest(diff: "+let x = 1"))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.proceed)
        XCTAssertTrue(outcome.bodyAddendum.contains("review_captain"))
        XCTAssertTrue(outcome.bodyAddendum.contains("Verdict: `approve`"))
        XCTAssertNotNil(outcome.receipt)
    }

    func testBlockingFindingBlocksWhenPolicyGates() async throws {
        let receiptJSON = receiptJSON(verdict: "blocking", blocking: true, withFindings: true)
        let host = makeHost(stdout: receiptJSON)
        let preflight = ReviewBotPreflight(
            host: host,
            config: ReviewBotConfig(gateOnBlocking: true)
        )
        let outcome = await preflight.run(makeRequest(diff: "+secret"))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.blocked)
        XCTAssertTrue(outcome.bodyAddendum.contains("[blocking]"))
    }

    func testBlockingFindingProceedsWhenPolicyDoesNotGate() async throws {
        let receiptJSON = receiptJSON(verdict: "blocking", blocking: true, withFindings: true)
        let host = makeHost(stdout: receiptJSON)
        let preflight = ReviewBotPreflight(
            host: host,
            config: ReviewBotConfig(gateOnBlocking: false)
        )
        let outcome = await preflight.run(makeRequest(diff: "+secret"))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.proceed)
    }

    func testAttachToBodyOffSkipsRendering() async throws {
        let receiptJSON = receiptJSON(verdict: "approve", blocking: false)
        let host = makeHost(stdout: receiptJSON)
        let preflight = ReviewBotPreflight(
            host: host,
            config: ReviewBotConfig(attachToBody: false)
        )
        let outcome = await preflight.run(makeRequest(diff: "+let x = 1"))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.proceed)
        XCTAssertEqual(outcome.bodyAddendum, "")
    }

    func testInvocationFailureSurfacesAsSkipped() async throws {
        let host = ReviewCaptainHost(
            projectRoot: nil,
            environment: { [:] },
            binaryResolver: { nil },
            manifestResolver: { _ in nil },
            runner: { _, _, _, _ in
                ReviewCaptainProcessResult(exitCode: -1, stdout: "", stderr: "binary not found")
            }
        )
        let preflight = ReviewBotPreflight(host: host, config: ReviewBotConfig())
        let outcome = await preflight.run(makeRequest(diff: "+x"))
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.skipped(reason: .binaryUnavailable))
    }

    func testMergeIntoBodyAppendsWhenMissing() {
        let merged = ReviewBotPreflight.mergeIntoBody(
            "## Original PR body",
            addendum: "## Self-review (review_captain)\n- Verdict: `approve`"
        )
        XCTAssertTrue(merged.hasPrefix("## Original PR body"))
        XCTAssertTrue(merged.contains("Self-review"))
    }

    func testMergeIntoBodyReplacesExistingBlock() {
        let original = """
        ## Original

        ## Self-review (review_captain)
        - Verdict: `blocking`
        """
        let updated = ReviewBotPreflight.mergeIntoBody(
            original,
            addendum: "## Self-review (review_captain)\n- Verdict: `approve`"
        )
        XCTAssertFalse(updated.contains("blocking"))
        XCTAssertTrue(updated.contains("approve"))
        XCTAssertTrue(updated.contains("## Original"))
    }

    func testFileAllowListIsAppliedToChangedFiles() async throws {
        let stdoutBox = StdinCapture()
        let host = ReviewCaptainHost(
            projectRoot: nil,
            environment: { [:] },
            binaryResolver: { "/usr/bin/true" },
            manifestResolver: { _ in "/tmp/manifest.harn" },
            runner: { _, _, stdin, _ in
                stdoutBox.captured = stdin
                return ReviewCaptainProcessResult(
                    exitCode: 0,
                    stdout: ReviewBotPreflightTests.receiptJSONStandalone(verdict: "approve", blocking: false),
                    stderr: ""
                )
            }
        )
        let preflight = ReviewBotPreflight(
            host: host,
            config: ReviewBotConfig(fileAllowList: ["Sources/"])
        )
        let request = ReviewBotPreflightRequest(
            repo: "x/y",
            prNumber: 1,
            headSha: "a",
            baseSha: "b",
            diff: "+x",
            changedFiles: ["Sources/Foo.swift", "scripts/build.sh", "Tests/Bar.swift"]
        )
        let outcome = await preflight.run(request)
        XCTAssertEqual(outcome.decision, ReviewBotPreflightOutcome.Decision.proceed)
        let captured = stdoutBox.captured.replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(captured.contains("Sources/Foo.swift"), "expected allowed file; got: \(captured)")
        XCTAssertFalse(captured.contains("scripts/build.sh"))
        XCTAssertFalse(captured.contains("Tests/Bar.swift"))
    }

    private final class StdinCapture: @unchecked Sendable {
        var captured: String = ""
    }

    // MARK: - helpers

    private func makeRequest(diff: String = "+let x = 1") -> ReviewBotPreflightRequest {
        ReviewBotPreflightRequest(
            repo: "example-org/example-repo",
            prNumber: 235,
            headSha: "abc",
            baseSha: "def",
            diff: diff,
            changedFiles: ["Sources/Foo.swift"]
        )
    }

    private func makeHost(stdout: String) -> ReviewCaptainHost {
        ReviewCaptainHost(
            projectRoot: nil,
            environment: { [:] },
            binaryResolver: { "/usr/bin/true" },
            manifestResolver: { _ in "/tmp/manifest.harn" },
            runner: { _, _, _, _ in
                ReviewCaptainProcessResult(exitCode: 0, stdout: stdout, stderr: "")
            }
        )
    }

    private func receiptJSON(verdict: String, blocking: Bool, withFindings: Bool = false) -> String {
        ReviewBotPreflightTests.receiptJSONStandalone(
            verdict: verdict,
            blocking: blocking,
            withFindings: withFindings
        )
    }

    fileprivate static func receiptJSONStandalone(
        verdict: String,
        blocking: Bool,
        withFindings: Bool = false
    ) -> String {
        let findings = withFindings
            ? "{\"id\":\"f1\",\"severity\":\"blocking\",\"category\":\"secret\",\"title\":\"AWS key\",\"detail\":\"x\",\"suggestion\":\"rotate\",\"file\":null,\"line_start\":1,\"line_end\":1,\"source\":\"secret_scan\"}"
            : ""
        return """
        {"persona":"review_captain","kind":"review_receipt","schema_version":1,"repo":"example-org/example-repo","pr_number":235,"head_sha":"abc","base_sha":"def","verdict":"\(verdict)","blocking":\(blocking),"summary":"summary","findings":[\(findings)],"secret_scan_findings":[],"risky_paths":[],"missing_tests":[],"rounds":1,"self_review_skipped_reason":null,"handoff":null}
        """
    }
}
