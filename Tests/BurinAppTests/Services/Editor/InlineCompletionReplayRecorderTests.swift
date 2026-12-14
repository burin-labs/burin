import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class InlineCompletionReplayRecorderTests: XCTestCase {

    private var temporaryRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        temporaryRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-inline-completion-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
        try await super.tearDown()
    }

    func testRecordShownWritesTapeWithSchemaAndPrompt() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "test-session", eventStore: nil)
        let event = makeEvent(suggestion: "fn main() {}")
        let handle = recorder.recordShown(
            event,
            projectRoot: temporaryRoot.path,
            replayMode: .full
        )
        let unwrapped = try XCTUnwrap(handle)

        let tapePath = try XCTUnwrap(unwrapped.tapePath)
        let lines = try XCTUnwrap(linesFromTape(at: tapePath))
        XCTAssertEqual(lines.count, 1)
        let json = try parse(line: lines[0])
        XCTAssertEqual(json["schema"] as? String, InlineCompletionReplayRecorder.tapeSchema)
        XCTAssertEqual(json["event"] as? String, "shown")
        XCTAssertEqual(json["session_id"] as? String, "test-session")
        XCTAssertEqual(json["seq"] as? Int, 1)
        XCTAssertEqual(json["suggestion"] as? String, "fn main() {}")
        XCTAssertEqual(json["language"] as? String, "rust")
        XCTAssertEqual(json["completion_kind"] as? String, "ghost_text")
        XCTAssertEqual(json["local"] as? Bool, true)
        XCTAssertNotNil(json["context_hash"] as? String)

        let prompt = try XCTUnwrap(json["prompt"] as? [String: String])
        XCTAssertEqual(prompt["prefix"], event.prefix)
        XCTAssertEqual(prompt["suffix"], event.suffix)
    }

    func testMetadataOnlyReplayModeOmitsPrompt() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "metadata-only", eventStore: nil)
        let event = makeEvent(suggestion: "let x = 1")
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .metadataOnly)
        )
        let tapePath = try XCTUnwrap(handle.tapePath)
        let lines = try XCTUnwrap(linesFromTape(at: tapePath))
        let json = try parse(line: lines[0])
        XCTAssertNil(json["prompt"])
        XCTAssertEqual(json["suggestion"] as? String, "let x = 1")
    }

    func testReplayModeOffSkipsTapeButKeepsDecisionHandle() {
        let recorder = InlineCompletionReplayRecorder(sessionID: "off-mode", eventStore: nil)
        let event = makeEvent(suggestion: "anything")
        let handle = recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .off)
        XCTAssertNotNil(handle)
        XCTAssertNil(handle?.tapePath)
        let dir = recorder.sessionDirectory(projectRoot: temporaryRoot.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testRecordShownWritesNextEditChainMetadata() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "next-edit-session", eventStore: nil)
        let event = InlineCompletionReplayRecorder.ShownEvent(
            language: "swift",
            filePath: "/tmp/main.swift",
            cursorOffset: 42,
            provider: "deterministic",
            modelID: "same-buffer-token-propagation",
            local: true,
            prefix: "print(",
            suffix: ")\n",
            suggestion: "displayName",
            cached: false,
            timedOut: false,
            latencyMs: 0,
            usage: .noInference,
            completionKind: .nextEdit,
            chainID: "chain-1",
            candidateIndex: 2,
            replacementRange: NSRange(location: 42, length: 8),
            originalText: "userName"
        )
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .full)
        )

        let tapePath = try XCTUnwrap(handle.tapePath)
        let lines = try XCTUnwrap(linesFromTape(at: tapePath))
        let json = try parse(line: lines[0])
        XCTAssertEqual(json["completion_kind"] as? String, "next_edit")
        XCTAssertEqual(json["chain_id"] as? String, "chain-1")
        XCTAssertEqual(json["candidate_index"] as? Int, 2)
        XCTAssertEqual(json["original_text"] as? String, "userName")
        let range = try XCTUnwrap(json["replacement_range"] as? [String: Any])
        XCTAssertEqual(range["location"] as? Int, 42)
        XCTAssertEqual(range["length"] as? Int, 8)
    }

    func testRecordDecisionAppendsLineAndQueuesTrustHandoff() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "decision-session", eventStore: nil)
        let event = makeEvent(suggestion: "println!(\"hi\")")
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .full)
        )
        recorder.recordDecision(
            handle,
            decision: .accepted,
            decisionLatencyMs: 318.5,
            emitToTrustGraph: true
        )

        let tapePath = try XCTUnwrap(handle.tapePath)
        let lines = try XCTUnwrap(linesFromTape(at: tapePath))
        XCTAssertEqual(lines.count, 2)
        let decision = try parse(line: lines[1])
        XCTAssertEqual(decision["event"] as? String, "decision")
        XCTAssertEqual(decision["decision"] as? String, "accepted")
        XCTAssertEqual(decision["decision_latency_ms"] as? Double, 318.5)

        let queued = recorder.consumePendingTrustHandoffs()
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.handle.recordID, handle.recordID)
        XCTAssertTrue(recorder.consumePendingTrustHandoffs().isEmpty)
    }

    func testSupersededDecisionDoesNotQueueTrustHandoff() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "superseded-session", eventStore: nil)
        let event = makeEvent(suggestion: "let y = 2")
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .full)
        )
        recorder.recordDecision(
            handle,
            decision: .superseded,
            decisionLatencyMs: 12,
            emitToTrustGraph: true
        )
        XCTAssertTrue(recorder.consumePendingTrustHandoffs().isEmpty)
    }

    func testMarkTrustEmittedAppendsTrustEmittedLine() throws {
        let recorder = InlineCompletionReplayRecorder(sessionID: "trust-emit", eventStore: nil)
        let event = makeEvent(suggestion: "return")
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .full)
        )
        recorder.recordDecision(
            handle,
            decision: .accepted,
            decisionLatencyMs: 100,
            emitToTrustGraph: true
        )
        let queued = recorder.consumePendingTrustHandoffs()
        recorder.markTrustEmitted(queued)

        let tapePath = try XCTUnwrap(handle.tapePath)
        let lines = try XCTUnwrap(linesFromTape(at: tapePath))
        XCTAssertEqual(lines.count, 3)
        let trust = try parse(line: lines[2])
        XCTAssertEqual(trust["event"] as? String, "trust_emitted")
        XCTAssertEqual(trust["record_id"] as? String, handle.recordID)
    }

    func testCentralEventStoreWritesShownDecisionAndUsageRecords() throws {
        let store = InlineCompletionEventStore()
        let recorder = InlineCompletionReplayRecorder(sessionID: "central-events", eventStore: store)
        let event = makeEvent(suggestion: "println!(\"hi\")")
        recorder.recordModelUsage(
            provider: event.provider, model: event.modelID, usage: event.usage,
            contextHash: event.contextHash, projectRoot: temporaryRoot.path
        )
        let handle = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .metadataOnly)
        )
        recorder.recordDecision(
            handle,
            decision: .accepted,
            decisionLatencyMs: 25,
            emitToTrustGraph: false
        )

        let eventLines = try XCTUnwrap(linesFromTape(at: store.eventsURL(projectRoot: temporaryRoot.path)))
        XCTAssertEqual(eventLines.count, 2)
        let shown = try parse(line: eventLines[0])
        XCTAssertEqual(shown["schema"] as? String, InlineCompletionEventStore.eventSchema)
        XCTAssertEqual(shown["event"] as? String, "shown")
        XCTAssertEqual(shown["completion_kind"] as? String, "inline_insert")
        XCTAssertEqual(shown["record_id"] as? String, handle.recordID)
        XCTAssertNil(shown["prompt"])
        XCTAssertNotNil(shown["prompt_hash"] as? String)
        XCTAssertTrue((shown["context_hash"] as? String)?.hasPrefix("sha256:") == true)
        let proposal = try XCTUnwrap(shown["proposal"] as? [String: Any])
        XCTAssertEqual(proposal["insert_text"] as? String, "")
        XCTAssertEqual(proposal["text_recorded"] as? Bool, false)
        XCTAssertNil(proposal["original_text"])
        let context = try XCTUnwrap(shown["context"] as? [String: Any])
        XCTAssertEqual(context["prefix"] as? String, "")
        XCTAssertEqual(context["suffix"] as? String, "")

        let decision = try parse(line: eventLines[1])
        XCTAssertEqual(decision["event"] as? String, "decision")
        XCTAssertEqual(decision["decision"] as? String, "accepted")
        XCTAssertEqual(decision["accepted"] as? Bool, true)

        let usageURL = temporaryRoot
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("usage.ndjson", isDirectory: false)
        let usageLines = try XCTUnwrap(linesFromTape(at: usageURL))
        XCTAssertEqual(usageLines.count, 1)
        let usage = try parse(line: usageLines[0])
        XCTAssertEqual(usage["schema_version"] as? Int, 3)
        XCTAssertEqual(usage["surface"] as? String, "completion")
        XCTAssertEqual(usage["provider"] as? String, event.provider)
        XCTAssertEqual(usage["model"] as? String, event.modelID)
        XCTAssertEqual(usage["completion_kind"] as? String, "inline_insert")
        XCTAssertEqual(usage["event"] as? String, "model_result")
    }

    func testCentralEventStoreRecordsProposalTextOnlyInFullMode() throws {
        let store = InlineCompletionEventStore()
        let recorder = InlineCompletionReplayRecorder(sessionID: "central-events-full", eventStore: store)
        let event = makeEvent(suggestion: "println!(\"hi\")")
        _ = try XCTUnwrap(
            recorder.recordShown(event, projectRoot: temporaryRoot.path, replayMode: .full)
        )

        let eventLines = try XCTUnwrap(linesFromTape(at: store.eventsURL(projectRoot: temporaryRoot.path)))
        let shown = try parse(line: eventLines[0])
        let proposal = try XCTUnwrap(shown["proposal"] as? [String: Any])
        XCTAssertEqual(proposal["insert_text"] as? String, event.suggestion)
        XCTAssertEqual(proposal["text_recorded"] as? Bool, true)
        let context = try XCTUnwrap(shown["context"] as? [String: Any])
        XCTAssertEqual(context["prefix"] as? String, event.prefix)
        XCTAssertEqual(context["suffix"] as? String, event.suffix)
    }

    func testSharedUsageLogPreservesPartialCostAndMeasuredZero() throws {
        let store = InlineCompletionEventStore()
        let recorder = InlineCompletionReplayRecorder(sessionID: "partial-usage", eventStore: store)
        let partial = InlineCompletionUsage(
            inputTokens: 1000, outputTokens: 4, cacheReadTokens: 100, cacheWriteTokens: 0,
            costUSD: 0.0001449, knownCostUSD: 0.0001449, providerCallCount: 1,
            unpricedCalls: 1, usageUnknownCalls: 1, accountingStatus: .partial
        )
        recorder.recordModelUsage(
            provider: "openai", model: "model", usage: partial,
            contextHash: "partial", projectRoot: temporaryRoot.path
        )
        recorder.recordModelUsage(
            provider: "local", model: "model", usage: .noInference,
            contextHash: "zero", projectRoot: temporaryRoot.path
        )
        _ = try XCTUnwrap(recorder.recordShown(
            makeEvent(suggestion: "cached"), projectRoot: temporaryRoot.path, replayMode: .metadataOnly
        ))
        let url = temporaryRoot.appendingPathComponent(".burin/usage.ndjson")
        let lines = try XCTUnwrap(linesFromTape(at: url))
        XCTAssertEqual(lines.count, 2)
        let partialRow = try parse(line: lines[0])
        XCTAssertEqual(partialRow["schema_version"] as? Int, 3)
        XCTAssertNil(partialRow["cost_usd"])
        XCTAssertEqual(partialRow["known_cost_usd"] as? Double, 0.0001449)
        XCTAssertEqual(partialRow["provider_call_count"] as? Int, 1)
        XCTAssertEqual(partialRow["unpriced_calls"] as? Int, 1)
        XCTAssertEqual(partialRow["usage_unknown_calls"] as? Int, 1)
        XCTAssertEqual(partialRow["input_tokens"] as? Int, 1000)
        XCTAssertEqual(partialRow["cache_read_tokens"] as? Int, 100)
        let zeroRow = try parse(line: lines[1])
        XCTAssertEqual(zeroRow["cost_usd"] as? Double, 0)
        XCTAssertEqual(zeroRow["known_cost_usd"] as? Double, 0)
        XCTAssertEqual(zeroRow["provider_call_count"] as? Int, 0)
        XCTAssertEqual(zeroRow["unpriced_calls"] as? Int, 0)
        recorder.recordModelUsage(
            provider: "openai", model: "model", usage: nil,
            contextHash: "unobserved", projectRoot: temporaryRoot.path
        )
        let allLines = try XCTUnwrap(linesFromTape(at: url))
        XCTAssertEqual(allLines.count, 3)
        let unavailable = try parse(line: allLines[2])
        XCTAssertEqual(unavailable["event"] as? String, "unreported")
        XCTAssertEqual(unavailable["known_cost_usd"] as? Double, 0)
        XCTAssertNil(unavailable["input_tokens"])
        XCTAssertNil(unavailable["output_tokens"])
        XCTAssertNil(unavailable["provider_call_count"])
        XCTAssertNil(unavailable["unpriced_calls"])
        XCTAssertNil(unavailable["usage_unknown_calls"])
        XCTAssertNil(unavailable["cost_usd"])
    }

    func testContextHashIsStableAcrossInputs() {
        let first = InlineCompletionReplayRecorder.contextHash(
            prefix: "let x = ",
            suffix: "\n",
            modelID: "qwen2.5-coder:1.5b",
            language: "swift"
        )
        let same = InlineCompletionReplayRecorder.contextHash(
            prefix: "let x = ",
            suffix: "\n",
            modelID: "qwen2.5-coder:1.5b",
            language: "swift"
        )
        let different = InlineCompletionReplayRecorder.contextHash(
            prefix: "let x = 1",
            suffix: "\n",
            modelID: "qwen2.5-coder:1.5b",
            language: "swift"
        )
        XCTAssertEqual(first, same)
        XCTAssertNotEqual(first, different)
        XCTAssertEqual(first.count, 64)
    }

    // MARK: - Fixtures

    private func makeEvent(suggestion: String, usage: InlineCompletionUsage = .noInference) -> InlineCompletionReplayRecorder.ShownEvent {
        InlineCompletionReplayRecorder.ShownEvent(
            language: "rust",
            filePath: "/tmp/main.rs",
            cursorOffset: 10,
            provider: "ollama",
            modelID: "qwen2.5-coder:1.5b",
            local: true,
            prefix: "fn main() {\n  ",
            suffix: "\n}",
            suggestion: suggestion,
            cached: false,
            timedOut: false,
            latencyMs: 87.0,
            usage: usage
        )
    }

    private func linesFromTape(at url: URL) -> [String]? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private func parse(line: String) throws -> [String: Any] {
        let data = Data(line.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }
}
