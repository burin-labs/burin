import XCTest
@testable import BurinCore

final class ReviewCaptainHostTests: XCTestCase {
    func testDefaultReviewRunnerDrainsStdoutBeforeChildReadsInput() throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:] == ["run", "fixture-manifest"]
        sys.stdout.write("x" * 262144)
        sys.stdout.flush()
        payload = sys.stdin.buffer.read()
        sys.stderr.write("received=" + str(len(payload)))
        sys.stderr.flush()
        sys.exit(0)
        """)
        defer { fixture.remove() }
        let input = String(repeating: "request", count: 64 * 1024)
        let result = ReviewCaptainHost.defaultRunner(
            fixture.executable.path, "fixture-manifest", input, [:]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout == String(repeating: "x", count: 262_144), "All stdout bytes must survive")
        XCTAssertEqual(result.stderr, "received=\(input.utf8.count)")
    }

    private var tempProject: URL!
    private var manifestPath: String!

    override func setUpWithError() throws {
        tempProject = FileManager.default.temporaryDirectory
            .appendingPathComponent("review-captain-host-\(UUID().uuidString)", isDirectory: true)
        let manifestDir = tempProject.appendingPathComponent(".burin/personas/review_captain", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        let manifestURL = manifestDir.appendingPathComponent("manifest.harn")
        try "// stub".write(to: manifestURL, atomically: true, encoding: .utf8)
        manifestPath = manifestURL.path
    }

    override func tearDownWithError() throws {
        if let tempProject {
            try? FileManager.default.removeItem(at: tempProject)
        }
    }

    func testReviewParsesReceiptFromStdout() async throws {
        let stdout = """
        [INFO] [secret_scan.audit] secret scan completed
        {"persona":"review_captain","kind":"review_receipt","schema_version":1,"repo":"example-org/example-repo","pr_number":42,"head_sha":"abc","base_sha":"def","verdict":"approve","blocking":false,"summary":"all clear","findings":[],"secret_scan_findings":[],"risky_paths":[],"missing_tests":[],"rounds":1,"self_review_skipped_reason":null,"handoff":null}
        """
        let scripted = ScriptedRunner(stdout: stdout)
        let host = makeHost(runner: scripted.runner)

        let request = makeRequest(diff: "+let answer = 42")
        let result = try await host.review(request)

        XCTAssertEqual(result.verdict, .approve)
        XCTAssertEqual(result.blocking, false)
        XCTAssertEqual(result.repo, "example-org/example-repo")
        XCTAssertEqual(result.prNumber, 42)
        XCTAssertEqual(result.summary, "all clear")
        XCTAssertEqual(scripted.invocations.count, 1)
        XCTAssertEqual(scripted.invocations[0].arguments, ["run", manifestPath])
        XCTAssertTrue(scripted.invocations[0].stdin.contains("\"diff\":\"+let answer = 42\""))
    }

    func testReviewSurfacesBlockingFinding() async throws {
        let stdout = #"""
        {"persona":"review_captain","kind":"review_receipt","schema_version":1,"repo":"x/y","pr_number":1,"head_sha":"a","base_sha":"b","verdict":"blocking","blocking":true,"summary":"1 blocking","findings":[{"id":"f1","severity":"blocking","category":"secret","title":"AWS access key","detail":"detected","suggestion":"rotate","file":null,"line_start":4,"line_end":4,"source":"secret_scan"}],"secret_scan_findings":[{"detector":"aws-access-key-id","title":"AWS access key id","line":4,"redacted":"AKIA…CDEF","fingerprint":"abc"}],"risky_paths":[],"missing_tests":[],"rounds":0,"self_review_skipped_reason":null,"handoff":"merge_captain"}
        """#
        let host = makeHost(runner: ScriptedRunner(stdout: stdout).runner)
        let result = try await host.review(makeRequest())
        XCTAssertEqual(result.verdict, .blocking)
        XCTAssertTrue(result.blocking)
        XCTAssertEqual(result.findings.count, 1)
        XCTAssertEqual(result.findings.first?.severity, "blocking")
        XCTAssertEqual(result.handoff, "merge_captain")
        XCTAssertEqual(result.secretScanFindings.first?.detector, "aws-access-key-id")
    }

    func testNonZeroExitCodeIsSurfacedAsError() async throws {
        let host = makeHost(runner: ScriptedRunner(stdout: "", stderr: "boom", exitCode: 7).runner)
        do {
            _ = try await host.review(makeRequest())
            XCTFail("expected error")
        } catch ReviewCaptainHostError.harnInvocationFailed(let code, let output) {
            XCTAssertEqual(code, 7)
            XCTAssertTrue(output.contains("boom"))
        }
    }

    func testStdoutWithoutJSONFailsCleanly() async throws {
        let host = makeHost(runner: ScriptedRunner(stdout: "plain text only").runner)
        do {
            _ = try await host.review(makeRequest())
            XCTFail("expected error")
        } catch ReviewCaptainHostError.invalidReceipt(let snippet) {
            XCTAssertTrue(snippet.contains("plain text only"))
        }
    }

    func testManifestNotFoundIsSurfaced() async throws {
        let host = ReviewCaptainHost(
            projectRoot: nil,
            environment: { [:] },
            binaryResolver: { "/bin/echo" },
            manifestResolver: { _ in nil },
            runner: { _, _, _, _ in
                ReviewCaptainProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
        )
        do {
            _ = try await host.review(makeRequest())
            XCTFail("expected manifest error")
        } catch ReviewCaptainHostError.manifestNotFound {
            // expected
        }
    }

    func testProjectReviewCaptainManifestRequiresWorkspaceTrust() {
        let untrusted = ReviewCaptainManifestDiscovery.candidatePaths(
            projectRoot: tempProject.path,
            environment: [:],
            workspaceTrust: .untrusted
        )
        XCTAssertFalse(untrusted.contains { $0.path.hasPrefix(tempProject.path) })

        let trusted = ReviewCaptainManifestDiscovery.candidatePaths(
            projectRoot: tempProject.path,
            environment: [:],
            workspaceTrust: .trusted
        )
        XCTAssertTrue(trusted.contains { $0.path == manifestPath })
    }

    func testLastJSONObjectScansPastLogLines() throws {
        let raw = """
        [INFO] starting
        [INFO] [secret_scan.audit] secret scan completed
        {"persona":"review_captain","kind":"review_receipt","schema_version":1,"repo":"a/b","pr_number":0,"head_sha":"","base_sha":"","verdict":"approve","blocking":false,"summary":"","findings":[],"secret_scan_findings":[],"risky_paths":[],"missing_tests":[],"rounds":0,"self_review_skipped_reason":null,"handoff":null}
        """
        let data = try XCTUnwrap(ReviewCaptainHost.lastJSONObject(in: raw))
        let decoded = try JSONDecoder().decode(ReviewCaptainResult.self, from: data)
        XCTAssertEqual(decoded.repo, "a/b")
    }

    func testLastJSONObjectPicksFinalReceiptWhenMultiplePresent() throws {
        let raw = """
        {"early":"line"}
        progress
        {"persona":"review_captain","kind":"review_receipt","schema_version":1,"repo":"final/one","pr_number":0,"head_sha":"","base_sha":"","verdict":"approve","blocking":false,"summary":"","findings":[],"secret_scan_findings":[],"risky_paths":[],"missing_tests":[],"rounds":0,"self_review_skipped_reason":null,"handoff":null}
        """
        let data = try XCTUnwrap(ReviewCaptainHost.lastJSONObject(in: raw))
        let decoded = try JSONDecoder().decode(ReviewCaptainResult.self, from: data)
        XCTAssertEqual(decoded.repo, "final/one")
    }

    // MARK: - helpers

    private func makeRequest(diff: String = "+x") -> ReviewCaptainRequest {
        ReviewCaptainRequest(
            repo: "example-org/example-repo",
            prNumber: 42,
            headSha: "abc",
            baseSha: "def",
            diff: diff,
            changedFiles: ["Sources/Foo.swift"],
            maxRounds: 1,
            dryRun: false,
            rubricPreset: "code",
            policyPath: nil
        )
    }

    private func makeHost(runner: @escaping ReviewCaptainHost.Runner) -> ReviewCaptainHost {
        let manifestPath = manifestPath ?? ""
        return ReviewCaptainHost(
            projectRoot: tempProject.path,
            environment: { [:] },
            binaryResolver: { "/usr/bin/true" },
            manifestResolver: { _ in manifestPath },
            runner: runner
        )
    }

    private final class ScriptedRunner: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var invocations: [ScriptedRunnerInvocation] = []
        private let stdout: String
        private let stderr: String
        private let exitCode: Int32

        init(stdout: String, stderr: String = "", exitCode: Int32 = 0) {
            self.stdout = stdout
            self.stderr = stderr
            self.exitCode = exitCode
        }

        var runner: ReviewCaptainHost.Runner {
            { [self] _, manifestPath, stdin, _ in
                self.lock.lock()
                self.invocations.append(ScriptedRunnerInvocation(
                    arguments: ["run", manifestPath],
                    stdin: stdin
                ))
                let response = ReviewCaptainProcessResult(
                    exitCode: self.exitCode,
                    stdout: self.stdout,
                    stderr: self.stderr
                )
                self.lock.unlock()
                return response
            }
        }
    }
}

private struct ScriptedRunnerInvocation {
    let arguments: [String]
    let stdin: String
}
