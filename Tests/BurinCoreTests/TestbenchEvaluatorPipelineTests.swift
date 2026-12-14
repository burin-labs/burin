//
//  TestbenchEvaluatorPipelineTests.swift
//  BurinCoreTests
//
//  Integration coverage for adopting `harn test-bench run` against a real
//  bundled Burin pipeline (`mode/evaluator.harn`). Demonstrates the full
//  bench round-trip — pinned clock, replayed LLM, FS overlay, deny-net,
//  and an event tape that replays byte-identically — using the same
//  pipeline production evals reach for the grader stage.
//
//  This is the "at least one full eval scenario records a tape, then
//  re-runs deterministically from it" acceptance criterion from #595.
//

import AcceptanceSupport
import BurinCore
import XCTest

final class TestbenchEvaluatorPipelineTests: XCTestCase {
    private static let pinnedClockMs: Int64 = 1_767_225_600_000 // 2026-01-01T00:00:00Z

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Testbench/evaluator", isDirectory: true)
    }

    private var evaluatorScript: String {
        packageRoot
            .appendingPathComponent("Sources/BurinCore/Resources/pipelines/mode/evaluator.harn")
            .path
    }

    private func makeHarness() throws -> TestbenchHarness {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireResolved(
            TestbenchHarness.locate(),
            named: "harn"
        )
        return TestbenchHarness(binaryPath: binary)
    }

    /// Runs `mode/evaluator.harn` twice under identical bench config and
    /// asserts the emitted event tapes are byte-identical after stripping
    /// the runtime-version pin. This is the full eval-scenario record →
    /// replay determinism proof — the same primitive that powers #583's
    /// IDE replay surfaces.
    func testEvaluatorPipelineRecordsAndReplaysDeterministically() throws {
        let harness = try makeHarness()
        let llmFixture = fixturesDir.appendingPathComponent("llm.jsonl").path
        let inputJson = fixturesDir.appendingPathComponent("input.json").path

        XCTAssertTrue(FileManager.default.fileExists(atPath: evaluatorScript), "Bundled evaluator pipeline missing at \(evaluatorScript)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: llmFixture), "Evaluator LLM fixture missing at \(llmFixture)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputJson), "Evaluator input fixture missing at \(inputJson)")

        // Use one overlay root for both runs so the output JSON path the
        // pipeline writes is identical record-to-record — keeps the tape
        // comparison anchored on the script's behavior rather than on a
        // per-run UUID. The overlay is in-memory anyway: nothing leaks to
        // disk between runs. Tapes go to a sibling scratch dir so they
        // land on the real filesystem instead of being trapped inside
        // the overlay.
        let overlay = try TestbenchHarness.makeScratchDir(
            label: "evaluator-overlay",
            in: packageRoot,
            teardownOn: self
        )
        let tapeDir = try TestbenchHarness.makeScratchDir(
            label: "evaluator-tape",
            in: packageRoot,
            teardownOn: self
        )
        let firstTape = tapeDir.appendingPathComponent("first.tape")
        let secondTape = tapeDir.appendingPathComponent("second.tape")

        let firstResult = try runEvaluator(
            harness: harness,
            scratch: overlay,
            tape: firstTape.path,
            llmFixture: llmFixture,
            inputJson: inputJson
        )
        XCTAssertTrue(firstResult.succeeded, firstResult.stderr)

        let secondResult = try runEvaluator(
            harness: harness,
            scratch: overlay,
            tape: secondTape.path,
            llmFixture: llmFixture,
            inputJson: inputJson
        )
        XCTAssertTrue(secondResult.succeeded, secondResult.stderr)

        XCTAssertEqual(
            stripVolatile(firstResult.tapeRecords),
            stripVolatile(secondResult.tapeRecords),
            "Bench tape body must replay byte-identical across runs"
        )
        // The bundled stdlib logger still reads real wall time for its
        // `ts` field (harn-side concern outside the testbench mock-clock
        // contract). The structural record stream — which is what #583
        // ultimately consumes — is the authoritative determinism signal.

        // The structured event tape carries the LLM call, the input JSON
        // read, and the output JSON write — proving the bench captured the
        // full host-boundary surface of a real eval pipeline.
        let records = firstResult.tapeRecords.joined(separator: "\n")
        XCTAssertTrue(records.contains("\"kind\":\"llm_call\""), "evaluator tape must include an llm_call record")
        XCTAssertTrue(records.contains("\"kind\":\"file_read\""), "evaluator tape must include a file_read record")
        XCTAssertTrue(records.contains("\"kind\":\"file_write\""), "evaluator tape must include a file_write record")
    }

    // MARK: - Helpers

    private func runEvaluator(
        harness: TestbenchHarness,
        scratch: URL,
        tape: String,
        llmFixture: String,
        inputJson: String
    ) throws -> TestbenchResult {
        let outputJson = scratch.appendingPathComponent("evaluator-output.json").path
        return try harness.run(
            scriptPath: evaluatorScript,
            options: .init(
                startAtMs: Self.pinnedClockMs,
                fsOverlayRoot: scratch.path,
                emitTapePath: tape,
                argv: [inputJson, outputJson],
                extraEnvironment: [
                    "BURIN_LLM_MOCK_PATH": llmFixture,
                    "BURIN_PIPELINE_INPUT_JSON": "{}"
                ],
                timeout: 60
            )
        )
    }

    /// Strip the bundled-runtime-version pin so the comparison survives
    /// `.harn-version` bumps inside the same minor.
    private func stripVolatile(_ records: [String]) -> [String] {
        records.map { record in
            record.replacingOccurrences(
                of: #""harn_version":"[^"]+""#,
                with: #""harn_version":"<pinned>""#,
                options: .regularExpression
            )
        }
    }
}
