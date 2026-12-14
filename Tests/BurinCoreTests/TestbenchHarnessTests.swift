//
//  TestbenchHarnessTests.swift
//  BurinCoreTests
//
//  End-to-end coverage for the Swift `TestbenchHarness` wrapper around
//  `harn test-bench run`. Each case drives a small `.harn` script through
//  the harness and asserts the observable behaviors the testbench composes:
//  pinned virtual clock, replayed LLM responses, copy-on-write FS overlay,
//  deny-by-default network egress, and deterministic event tapes.
//
//  Tests skip cleanly when the harn binary is unavailable so contributors
//  without a bundled runtime do not see spurious failures.
//

import AcceptanceSupport
import BurinCore
import XCTest

final class TestbenchHarnessTests: XCTestCase {
    private static let pinnedClockMs: Int64 = 1_767_225_600_000 // 2026-01-01T00:00:00Z

    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Testbench", isDirectory: true)
    }

    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func makeHarness() throws -> TestbenchHarness {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireResolved(
            TestbenchHarness.locate(),
            named: "harn"
        )
        return TestbenchHarness(binaryPath: binary)
    }

    private func fixture(_ name: String) -> String {
        fixturesDir.appendingPathComponent(name).path
    }

    func testDefaultTimeoutUsesSharedSemanticSubprocessPolicy() {
        XCTAssertEqual(
            TestbenchOptions().timeout,
            TestProcessRunner.semanticSubprocessTimeout,
            "Testbench semantic tests must not restore a shorter load-sensitive deadline"
        )
    }

    func testInvocationProjectsEveryTypedOptionInCliOrder() {
        let harness = TestbenchHarness(binaryPath: "/opt/burin/bin/harn")
        let invocation = harness.invocation(
            scriptPath: "/workspace/test.harn",
            options: .init(
                startAtMs: Self.pinnedClockMs,
                clockPaused: false,
                llmFixturePath: "/fixtures/llm.jsonl",
                llmRecordPath: "/recordings/llm.jsonl",
                fsOverlayRoot: "/workspace/overlay",
                processReplayPath: "/recordings/process.jsonl",
                processRecordPath: "/recordings/process-out.jsonl",
                processWasiDir: "/fixtures/wasi",
                emitTapePath: "/artifacts/run.tape",
                emitDiffPath: "/artifacts/run.diff",
                networkDeny: false,
                allowedHosts: ["api.example.com", "10.0.0.0/8"],
                runtime: .des,
                argv: ["input.json", "output.json"],
                extraEnvironment: ["BURIN_CACHE_DISABLE": "0", "TESTBENCH_SENTINEL": "present"],
                timeout: 42
            )
        )

        XCTAssertEqual(invocation.executableURL.path, "/opt/burin/bin/harn")
        XCTAssertEqual(invocation.timeout, 42)
        XCTAssertEqual(invocation.environment["BURIN_CACHE_DISABLE"], "0")
        XCTAssertEqual(invocation.environment["TESTBENCH_SENTINEL"], "present")
        XCTAssertEqual(invocation.arguments, [
            "test-bench", "run",
            "--clock", "real",
            "--start-at", String(Self.pinnedClockMs),
            "--llm-fixture", "/fixtures/llm.jsonl",
            "--llm-record", "/recordings/llm.jsonl",
            "--fs-overlay", "/workspace/overlay",
            "--process-replay", "/recordings/process.jsonl",
            "--process-record", "/recordings/process-out.jsonl",
            "--process-wasi", "/fixtures/wasi",
            "--emit-tape", "/artifacts/run.tape",
            "--emit-diff", "/artifacts/run.diff",
            "--network", "real",
            "--allow-host", "api.example.com",
            "--allow-host", "10.0.0.0/8",
            "--runtime", "des",
            "/workspace/test.harn", "--", "input.json", "output.json"
        ])
    }

    // MARK: - Clock

    func testClockIsPinnedToStartAt() throws {
        let harness = try makeHarness()
        let result = try harness.run(
            scriptPath: fixture("clock_pinned.harn"),
            options: .init(startAtMs: Self.pinnedClockMs)
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        XCTAssertTrue(
            result.stdout.contains("now=\(Self.pinnedClockMs)"),
            "now_ms() should observe the pinned virtual clock; got stdout=\(result.stdout)"
        )
    }

    // MARK: - LLM fixture replay

    func testLlmFixtureReplaysResponses() throws {
        let harness = try makeHarness()
        let result = try harness.run(
            scriptPath: fixture("llm_fixture.harn"),
            options: .init(
                startAtMs: Self.pinnedClockMs,
                llmFixturePath: fixture("llm_fixture.jsonl")
            )
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        XCTAssertTrue(
            result.stdout.contains("first=hello world"),
            "JSONL replay should populate the first llm_call result; got stdout=\(result.stdout)"
        )
        XCTAssertTrue(
            result.stdout.contains("second=follow-up response"),
            "JSONL replay should advance FIFO through subsequent calls; got stdout=\(result.stdout)"
        )
    }

    // MARK: - FS overlay

    func testFsOverlayIsolatesWrites() throws {
        let harness = try makeHarness()
        let scratch = try TestbenchHarness.makeScratchDir(
            label: "fs-overlay",
            in: Self.packageRoot,
            teardownOn: self
        )
        let diff = scratch.appendingPathComponent("fs.diff")
        let sentinel = scratch.appendingPathComponent("sentinel.txt")

        let result = try harness.run(
            scriptPath: fixture("fs_overlay.harn"),
            options: .init(
                startAtMs: Self.pinnedClockMs,
                fsOverlayRoot: scratch.path,
                emitDiffPath: diff.path,
                argv: [scratch.path]
            )
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel.path),
            "Overlay writes must not leak onto the real filesystem"
        )
        let overlay = result.overlayDiff ?? ""
        XCTAssertTrue(
            overlay.contains("sentinel.txt") && overlay.contains("+overlay-only"),
            "Overlay diff should describe the pending write; got diff=\(overlay)"
        )
    }

    // MARK: - Network deny-by-default

    func testNetworkIsDeniedByDefault() throws {
        let harness = try makeHarness()
        let result = try harness.run(
            scriptPath: fixture("network_deny.harn"),
            options: .init(startAtMs: Self.pinnedClockMs)
        )
        XCTAssertFalse(
            result.succeeded,
            "Outbound fetch under --network deny must abort the run; stdout=\(result.stdout) stderr=\(result.stderr)"
        )
        XCTAssertTrue(
            result.stderr.contains("tool_rejected") && result.stderr.contains("effect ceiling"),
            "Denied request should surface the typed effect-ceiling rejection on stderr; got stderr=\(result.stderr)"
        )
        XCTAssertFalse(
            result.stdout.contains("post-fetch"),
            "Denied request must short-circuit before subsequent statements"
        )
    }

    // MARK: - Event tape

    func testEventTapeCapturesClockLlmAndFsRecords() throws {
        let harness = try makeHarness()
        let scratch = try TestbenchHarness.makeScratchDir(
            label: "tape-capture",
            in: Self.packageRoot,
            teardownOn: self
        )
        let tape = scratch.appendingPathComponent("run.tape")

        let result = try harness.run(
            scriptPath: fixture("tape_replay.harn"),
            options: .init(
                startAtMs: Self.pinnedClockMs,
                llmFixturePath: fixture("tape_replay.jsonl"),
                fsOverlayRoot: scratch.path,
                emitTapePath: tape.path,
                argv: [scratch.path]
            )
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        let records = result.tapeRecords
        XCTAssertTrue(records.contains(where: { $0.contains("\"kind\":\"clock_read\"") }), "tape must include clock_read")
        XCTAssertTrue(records.contains(where: { $0.contains("\"kind\":\"llm_call\"") }), "tape must include llm_call")
        XCTAssertTrue(records.contains(where: { $0.contains("\"kind\":\"file_write\"") }), "tape must include file_write")
    }

    // MARK: - Deterministic record/replay

    func testRecordedTapeReplaysDeterministically() throws {
        let harness = try makeHarness()
        let scratch = try TestbenchHarness.makeScratchDir(
            label: "tape-replay",
            in: Self.packageRoot,
            teardownOn: self
        )
        let firstTape = scratch.appendingPathComponent("first.tape")
        let secondTape = scratch.appendingPathComponent("second.tape")

        let opts = TestbenchOptions(
            startAtMs: Self.pinnedClockMs,
            llmFixturePath: fixture("tape_replay.jsonl"),
            fsOverlayRoot: scratch.path,
            argv: [scratch.path]
        )

        var firstOpts = opts
        firstOpts.emitTapePath = firstTape.path
        let first = try harness.run(scriptPath: fixture("tape_replay.harn"), options: firstOpts)
        XCTAssertTrue(first.succeeded, first.stderr)

        var secondOpts = opts
        secondOpts.emitTapePath = secondTape.path
        let second = try harness.run(scriptPath: fixture("tape_replay.harn"), options: secondOpts)
        XCTAssertTrue(second.succeeded, second.stderr)

        XCTAssertEqual(
            normalizeForReplayComparison(first.tapeRecords),
            normalizeForReplayComparison(second.tapeRecords),
            "Re-running the same script under identical bench config must produce a matching tape body"
        )
        XCTAssertEqual(
            first.stdout,
            second.stdout,
            "Re-running the same bench-mode script must produce identical stdout"
        )
    }

    // MARK: - DES runtime

    /// `--runtime des` pins all tokio tasks, timers, and FS callbacks onto a
    /// single OS thread. The constraint exists so tape replays are bit-exact
    /// for DES-safe scripts. Asserts the harness threads the flag through and
    /// that the script still completes successfully under the constrained
    /// scheduler — divergence would surface as a runtime error or a stalled
    /// run, not as a tape difference.
    func testDeterministicEventSimulationRuntimeRuns() throws {
        let harness = try makeHarness()
        let scratch = try TestbenchHarness.makeScratchDir(
            label: "des-runtime",
            in: Self.packageRoot,
            teardownOn: self
        )
        let tape = scratch.appendingPathComponent("des.tape")

        let result = try harness.run(
            scriptPath: fixture("tape_replay.harn"),
            options: .init(
                startAtMs: Self.pinnedClockMs,
                llmFixturePath: fixture("tape_replay.jsonl"),
                fsOverlayRoot: scratch.path,
                emitTapePath: tape.path,
                runtime: .des,
                argv: [scratch.path]
            )
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        let header = result.tapeLines?.first ?? ""
        XCTAssertTrue(
            header.contains("\"type\":\"header\""),
            "Tape under --runtime des must still carry the standard header line; got \(header)"
        )
    }

    // MARK: - Tape header schema

    /// The emitted tape must stay within the IDE decoder's reviewed format contract.
    func testEmittedTapeHeaderMatchesPinnedFormatVersion() throws {
        let harness = try makeHarness()
        let scratch = try TestbenchHarness.makeScratchDir(
            label: "tape-header",
            in: Self.packageRoot,
            teardownOn: self
        )
        let tape = scratch.appendingPathComponent("hdr.tape")

        let result = try harness.run(
            scriptPath: fixture("clock_pinned.harn"),
            options: .init(startAtMs: Self.pinnedClockMs, emitTapePath: tape.path)
        )
        XCTAssertTrue(result.succeeded, result.stderr)
        struct Header: Decodable {
            let type: String
            let version: Int
            let startedAtUnixMs: Int64
        }
        let line = try XCTUnwrap(result.tapeLines?.first, "The run must emit a tape header")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let header = try decoder.decode(Header.self, from: Data(line.utf8))
        XCTAssertEqual(header.type, "header", "First tape line must be the header record")
        struct DecoderContract: Decodable {
            let reviewedFormat: Int
        }
        let contract = try JSONDecoder().decode(
            DecoderContract.self,
            from: Data(contentsOf: Self.packageRoot.appendingPathComponent("spec/run-tape-decoder.json"))
        )
        XCTAssertGreaterThan(header.version, 0, "The emitted tape format must be measured")
        XCTAssertLessThanOrEqual(
            header.version, contract.reviewedFormat,
            "Tape format drift requires reviewing IDE replay consumers"
        )
        XCTAssertEqual(header.startedAtUnixMs, Self.pinnedClockMs, "Header must echo the pinned start clock")
    }

    // MARK: - Helpers

    /// Tape NDJSON records carry `monotonic_ms` (≥ 0) and `seq` (≥ 0) fields
    /// that match record-for-record between identical runs, but the test
    /// asserts the full record body. Strip the volatile `harn_version` so the
    /// comparison survives bundled-runtime bumps inside the same minor.
    private func normalizeForReplayComparison(_ records: [String]) -> [String] {
        records.map { record in
            record.replacingOccurrences(
                of: #""harn_version":"[^"]+""#,
                with: #""harn_version":"<pinned>""#,
                options: .regularExpression
            )
        }
    }
}
