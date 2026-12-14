import AcceptanceSupport
import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class PipelineTraceViewTests: XCTestCase {
    private func makeTranscriptStore(
        id: String = "tool-1",
        name: String = "search",
        kind: ACPToolKind = .search,
        executor: ACPToolExecutor? = .mcpServer(name: "linear"),
        lifecycle: ToolCallLifecycle = .completed,
        error: ToolCallError? = nil,
        totalDurationMs: UInt64? = 1_800,
        executionDurationMs: UInt64? = 1_250,
        startedAt: Date = Date(timeIntervalSince1970: 100)
    ) -> TranscriptStore {
        let store = TranscriptStore()
        store.apply(.beginToolCall(
            toolCallId: id,
            name: name,
            kind: kind,
            lifecycle: .pendingExecution,
            startedAt: startedAt
        ))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(
                title: "Search",
                executor: executor,
                lifecycle: lifecycle,
                rawInput: .object(["pattern": .string("pipeline trace")]),
                rawOutput: .object(["matches": .int(2)]),
                error: error,
                totalDurationMs: totalDurationMs,
                executionDurationMs: executionDurationMs,
                endedAt: lifecycle.isTerminal ? startedAt.addingTimeInterval(1.8) : nil
            )
        ))
        return store
    }

    /// Usage outlives its run in conversation-wide state; clearing, switching,
    /// or attaching another session publishes a different trace, which must
    /// not show the earlier run's tokens and cost.
    func testRunUsageShowsOnlyOnTheRunItWasMeasuredOn() {
        let measured = PipelineTrace()
        let usage = PipelineRunUsage(traceID: measured.id, text: "1.5K tokens, $0.0010")
        var published = measured
        published.startPhase(name: "agent")
        XCTAssertEqual(usage.text(for: published), "1.5K tokens, $0.0010")
        XCTAssertNil(usage.text(for: PipelineTrace()))
    }

    func testTranscriptToolCallRendersInPipelineTraceView() throws {
        let trace = PipelineTrace()
        let store = makeTranscriptStore()
        let view = PipelineTraceView(trace: trace, transcriptStore: store, isExpanded: true)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("How the agent worked"), "Missing trace header: \(texts)")
        XCTAssertTrue(texts.contains(where: { $0.contains("1 tool action") }), "Missing tool summary: \(texts)")
        XCTAssertTrue(texts.contains(where: { $0.contains("Search") }), "Missing transcript tool label: \(texts)")
        XCTAssertTrue(texts.contains("mcp:linear"), "Missing executor badge: \(texts)")
        XCTAssertTrue(texts.contains("1.8s"), "Missing total duration: \(texts)")
    }

    func testTranscriptErrorCategoryRendersPerSpan() throws {
        let trace = PipelineTrace()
        let store = makeTranscriptStore(
            lifecycle: .failed,
            error: ToolCallError(category: .permissionDenied, message: "denied by user"),
            totalDurationMs: 640,
            executionDurationMs: 420
        )
        let view = PipelineTraceView(trace: trace, transcriptStore: store, isExpanded: true)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("denied"), "Missing error category badge: \(texts)")
        XCTAssertTrue(texts.contains("640ms"), "Missing failed span duration: \(texts)")
    }

    func testContextReadinessRendersInExpandedPipelineTrace() throws {
        let tempDir = NSTemporaryDirectory() + "burin-trace-readiness-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        var trace = PipelineTrace()
        trace.recordContextReadiness(
            ProjectContextReadiness.capture(
                projectRoot: tempDir,
                now: Date(timeIntervalSince1970: 100)
            )
        )
        // Context provenance is a Debug-mode diagnostic, so the view reads a
        // suite where Debug mode is on rather than the developer's defaults.
        let suiteName = "PipelineTraceViewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suiteName))
        defaults.set(true, forKey: ConversationManager.debugModeDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let view = PipelineTraceView(
            trace: trace,
            transcriptStore: TranscriptStore(),
            isExpanded: true,
            debugModeDefaults: defaults
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("Context loaded"), "Missing context provenance header: \(texts)")
        XCTAssertTrue(texts.contains("Incomplete"), "Missing incomplete state: \(texts)")
        XCTAssertTrue(
            texts.contains("Burin hasn't finished reading this project yet."),
            "Missing plain-language readiness summary: \(texts)"
        )
        XCTAssertTrue(
            zip(texts, texts.dropFirst()).contains { pair in
                pair.0 == "Scan result" && pair.1 == "Missing"
            },
            "Missing scan result and its status: \(texts)"
        )
        XCTAssertFalse(texts.contains(where: { $0.contains("Context blocked") }), "Internal wording leaked: \(texts)")
    }

    func testTranscriptSpanReplacesSameCallLegacyToolSpan() {
        var trace = PipelineTrace()
        trace.startPhase(name: "fill")
        let startedAt = Date()
        trace.startSpan(
            callId: "tool-1",
            kind: .tool,
            name: "search",
            script: nil,
            metadata: ["tool_name": "search"]
        )
        trace.endSpan(
            callId: "tool-1",
            durationMs: 50,
            status: "ok",
            metadata: ["tool_name": "search"]
        )
        let store = makeTranscriptStore(startedAt: startedAt)

        let events = PipelineTracePresentation.events(from: trace, transcriptStore: store)
        XCTAssertEqual(events.filter { $0.callId == "tool-1" }.count, 1)
        XCTAssertEqual(events.first(where: { $0.callId == "tool-1" })?.durationMs, 1_800)
        XCTAssertEqual(metadataString(events[0], key: "executor"), "mcp:linear")
    }

    func testTranscriptProjectionIgnoresToolCallsFromBeforeTraceRun() {
        var trace = PipelineTrace()
        trace.startPhase(name: "fill")
        let staleStore = makeTranscriptStore(startedAt: Date(timeIntervalSince1970: 100))

        let events = PipelineTracePresentation.events(from: trace, transcriptStore: staleStore)
        XCTAssertTrue(events.isEmpty)
    }

    func testHeaderAndStatusPillsMatchLegacyScriptedToolSequence() {
        var legacyTrace = PipelineTrace()
        legacyTrace.startPhase(name: "fill")
        legacyTrace.startSpan(
            callId: "read-1",
            kind: .tool,
            name: "read",
            script: nil,
            metadata: ["tool_name": "read"]
        )
        legacyTrace.endSpan(callId: "read-1", durationMs: 200, status: "ok", metadata: ["tool_name": "read"])
        legacyTrace.startSpan(
            callId: "search-1",
            kind: .tool,
            name: "search",
            script: nil,
            metadata: ["tool_name": "search"]
        )
        legacyTrace.endSpan(callId: "search-1", durationMs: 300, status: "ok", metadata: ["tool_name": "search"])

        let store = TranscriptStore()
        let startedAt = Date(timeIntervalSince1970: 100)
        store.apply(.beginToolCall(
            toolCallId: "read-1",
            name: "read",
            kind: .read,
            lifecycle: .pendingExecution,
            startedAt: startedAt
        ))
        store.apply(.updateToolCall(
            toolCallId: "read-1",
            patch: ToolCallPatch(lifecycle: .completed, totalDurationMs: 200, endedAt: startedAt.addingTimeInterval(0.2))
        ))
        store.apply(.beginToolCall(
            toolCallId: "search-1",
            name: "search",
            kind: .search,
            lifecycle: .pendingExecution,
            startedAt: startedAt.addingTimeInterval(0.3)
        ))
        store.apply(.updateToolCall(
            toolCallId: "search-1",
            patch: ToolCallPatch(lifecycle: .completed, totalDurationMs: 300, endedAt: startedAt.addingTimeInterval(0.6))
        ))

        let transcriptTrace = PipelineTrace()
        XCTAssertEqual(
            PipelineTracePresentation.headerSummary(for: legacyTrace),
            PipelineTracePresentation.headerSummary(for: transcriptTrace, transcriptStore: store)
        )
        XCTAssertEqual(
            PipelineTracePresentation.statusPills(for: legacyTrace).map(\.label),
            PipelineTracePresentation.statusPills(for: transcriptTrace, transcriptStore: store).map(\.label)
        )
    }
}
