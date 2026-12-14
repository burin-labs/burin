@testable import BurinCore
import XCTest

final class HarnPipelineBridgeTests: XCTestCase {

    // MARK: - Phase mapping

    func testPhaseMapping() {
        let bridge = HarnPipelineBridge(agentDelegate: nil)

        bridge.pipelineDidStartPhase("preread", metadata: [:])
        bridge.pipelineDidEndPhase("preread", duration: 1.0, success: true)

        bridge.pipelineDidStartPhase("plan", metadata: [:])
        bridge.pipelineDidEndPhase("plan", duration: 2.0, success: true)

        bridge.pipelineDidStartPhase("scaffold", metadata: [:])
        bridge.pipelineDidEndPhase("scaffold", duration: 0.5, success: true)

        bridge.pipelineDidStartPhase("fill", metadata: [:])
        bridge.pipelineDidEndPhase("fill", duration: 3.0, success: true)

        bridge.pipelineDidStartPhase("verify", metadata: [:])
        bridge.pipelineDidEndPhase("verify", duration: 5.0, success: false)

        bridge.pipelineDidStartPhase("fix", metadata: [:])
        bridge.pipelineDidEndPhase("fix", duration: 2.0, success: true)

        XCTAssertEqual(bridge.trace.steps.count, 6)
        XCTAssertEqual(bridge.trace.steps[0].phase, "preread")
        XCTAssertEqual(bridge.trace.steps[0].status, .succeeded)
        XCTAssertEqual(bridge.trace.steps[4].phase, "verify")
        XCTAssertEqual(bridge.trace.steps[4].status, .failed)
    }

    // MARK: - Trace accumulation

    func testTraceAccumulatesBuiltinCalls() {
        let bridge = HarnPipelineBridge(agentDelegate: nil)

        bridge.pipelineDidStartPhase("scaffold", metadata: [:])
        bridge.pipelineDidFinishBuiltin("template_match", duration: 0.01)
        bridge.pipelineDidFinishBuiltin("compile_check", duration: 0.5)
        bridge.pipelineDidFinishBuiltin("outline_stubs", duration: 0.02)
        bridge.pipelineDidEndPhase("scaffold", duration: 1.0, success: true)

        XCTAssertEqual(bridge.trace.steps.count, 1)
        XCTAssertEqual(bridge.trace.steps[0].builtinCalls.count, 3)
    }

    // MARK: - Summary

    func testSummaryFormat() {
        let bridge = HarnPipelineBridge(agentDelegate: nil)

        bridge.pipelineDidStartPhase("plan", metadata: [:])
        bridge.pipelineDidFinishBuiltin("llm_call", duration: 5.0)
        bridge.pipelineDidEndPhase("plan", duration: 5.0, success: true)

        bridge.pipelineDidStartPhase("verify", metadata: [:])
        bridge.pipelineDidFinishBuiltin("run_tests", duration: 2.0)
        bridge.pipelineDidEndPhase("verify", duration: 2.0, success: true)

        let summary = bridge.summary()
        XCTAssertTrue(summary.contains("2 phases"))
        XCTAssertTrue(summary.contains("2 builtin calls"))
    }

    // MARK: - AgentDelegate forwarding

    func testProgressUpdatesToDelegate() {
        let mockDelegate = CapturingDelegate()
        let bridge = HarnPipelineBridge(agentDelegate: mockDelegate)

        bridge.pipelineDidStartPhase("plan", metadata: ["detail": "Analyzing code"])
        bridge.pipelineDidComplete(success: true, summary: "Done")

        XCTAssertEqual(mockDelegate.progressUpdates.count, 2)
        XCTAssertEqual(mockDelegate.progressUpdates[0].phase, .planning)
    }

    func testWarningForwarding() {
        let mockDelegate = CapturingDelegate()
        let bridge = HarnPipelineBridge(agentDelegate: mockDelegate)

        bridge.pipelineDidWarn("Retry exhausted")

        XCTAssertEqual(mockDelegate.warnings, ["Retry exhausted"])
    }

    func testRetryProgress() {
        let mockDelegate = CapturingDelegate()
        let bridge = HarnPipelineBridge(agentDelegate: mockDelegate)

        bridge.pipelineDidStartRetry(attempt: 2, of: 3)

        XCTAssertEqual(mockDelegate.progressUpdates.count, 1)
        XCTAssertEqual(mockDelegate.progressUpdates[0].fixCycle, 2)
    }

    func testFillProgress() {
        let mockDelegate = CapturingDelegate()
        let bridge = HarnPipelineBridge(agentDelegate: mockDelegate)

        bridge.pipelineDidFinishParallelItem(index: 3, of: 10)

        XCTAssertEqual(mockDelegate.progressUpdates.count, 1)
        XCTAssertEqual(mockDelegate.progressUpdates[0].fillsCompleted, 3)
        XCTAssertEqual(mockDelegate.progressUpdates[0].fillsTotal, 10)
    }

    // MARK: - PipelineTrace Step

    func testStepDuration() {
        let start = Date(timeIntervalSince1970: 100)
        let clock = ManualDateClock([
            start,
            start.addingTimeInterval(0.25)
        ])
        var trace = PipelineTrace(now: clock.now)
        trace.startPhase(name: "test")
        trace.endPhase(name: "test", success: true)

        XCTAssertNotNil(trace.steps[0].duration)
        XCTAssertEqual(trace.steps[0].duration!, 0.25, accuracy: 0.000_001)
    }

    func testStepStatusTransitions() {
        var trace = PipelineTrace()
        trace.startPhase(name: "phase1")
        XCTAssertEqual(trace.steps[0].status, .running)

        trace.endPhase(name: "phase1", success: true)
        XCTAssertEqual(trace.steps[0].status, .succeeded)

        trace.startPhase(name: "phase2")
        trace.endPhase(name: "phase2", success: false)
        XCTAssertEqual(trace.steps[1].status, .failed)
    }

    // MARK: - Span events

    func testStartAndEndSpan() {
        var trace = PipelineTrace()
        trace.startPhase(name: "test")
        trace.startSpan(callId: "c1", kind: .llm, name: "llm_call", script: "auto", metadata: ["model": "gpt-4o"])
        XCTAssertEqual(trace.steps[0].events.count, 1)
        XCTAssertEqual(trace.steps[0].events[0].callId, "c1")
        XCTAssertEqual(trace.steps[0].events[0].kind, .llm)
        XCTAssertEqual(trace.steps[0].events[0].model, "gpt-4o")
        XCTAssertEqual(trace.steps[0].events[0].status, .running)

        trace.endSpan(callId: "c1", durationMs: 1500, status: "ok", metadata: ["input_tokens": 100, "output_tokens": 200])
        XCTAssertEqual(trace.steps[0].events[0].status, .succeeded)
        XCTAssertEqual(trace.steps[0].events[0].durationMs, 1500)
        XCTAssertEqual(trace.steps[0].events[0].inputTokens, 100)
        XCTAssertEqual(trace.steps[0].events[0].outputTokens, 200)
    }

    func testSpanProgressUpdates() {
        var trace = PipelineTrace()
        trace.startPhase(name: "test")
        trace.startSpan(callId: "c2", kind: .llm, name: "llm_call", script: nil, metadata: [:])

        trace.updateSpanProgress(callId: "c2", delta: "Hello", accumulatedTokens: 1)
        XCTAssertEqual(trace.steps[0].events[0].streamingTokens, 1)
        XCTAssertEqual(trace.steps[0].events[0].streamingText, "Hello")

        trace.updateSpanProgress(callId: "c2", delta: " world", accumulatedTokens: 2)
        XCTAssertEqual(trace.steps[0].events[0].streamingTokens, 2)
        XCTAssertEqual(trace.steps[0].events[0].streamingText, "Hello world")
    }

    func testEndSpanWithError() {
        var trace = PipelineTrace()
        trace.startPhase(name: "test")
        trace.startSpan(callId: "c3", kind: .tool, name: "edit", script: "auto", metadata: [:])
        trace.endSpan(callId: "c3", durationMs: 500, status: "error", metadata: [:])
        XCTAssertEqual(trace.steps[0].events[0].status, .failed)
        XCTAssertTrue(trace.steps[0].events[0].isError)
    }

    func testEndSpanForUnknownCallIdIsNoOp() {
        var trace = PipelineTrace()
        trace.startPhase(name: "test")
        trace.startSpan(callId: "c4", kind: .llm, name: "llm_call", script: nil, metadata: [:])
        trace.endSpan(callId: "unknown", durationMs: 100, status: "ok", metadata: [:])
        // Original span unchanged
        XCTAssertEqual(trace.steps[0].events[0].status, .running)
    }

    func testSpanCreatesDefaultPhaseIfEmpty() {
        var trace = PipelineTrace()
        trace.startSpan(callId: "c5", kind: .llm, name: "llm_call", script: nil, metadata: [:])
        XCTAssertEqual(trace.steps.count, 1)
        XCTAssertEqual(trace.steps[0].phase, "default")
        XCTAssertEqual(trace.steps[0].events.count, 1)
    }

    func testBridgeRecordCallLifecycle() {
        let bridge = HarnPipelineBridge(agentDelegate: nil)
        bridge.pipelineDidStartPhase("verify", metadata: [:])
        bridge.recordCallStart(callId: "b1", callType: "llm", name: "llm_call", script: "auto", metadata: [:])
        XCTAssertEqual(bridge.trace.steps[0].events.count, 1)
        XCTAssertEqual(bridge.trace.steps[0].events[0].metadata["phase"] as? String, "verify")

        bridge.recordCallEnd(callId: "b1", callType: "llm", name: "llm_call", script: "auto", durationMs: 2000, status: "ok", metadata: ["input_tokens": 50, "output_tokens": 100])
        XCTAssertEqual(bridge.trace.steps[0].events[0].status, .succeeded)
        XCTAssertEqual(bridge.trace.steps[0].events[0].durationMs, 2000)
        XCTAssertEqual(bridge.trace.steps[0].events[0].metadata["phase"] as? String, "verify")
    }

    func testPromptAnchorAuditDetectsSystemPromptLeak() {
        let tokens = HarnPromptAnchorAudit.workspaceAnchorTokens(projectRoot: "/tmp/burin-anchor-leak-probe")
        let metadata: [String: Any] = [
            "request": [
                "messages": [
                    ["role": "user", "content": "Please mention burin-anchor-leak-probe in docs."],
                    ["role": "system", "content": "Workspace: /tmp/burin-anchor-leak-probe"]
                ]
            ]
        ]

        XCTAssertEqual(
            HarnPromptAnchorAudit.firstSystemPromptViolation(metadata: metadata, tokens: tokens),
            "/tmp/burin-anchor-leak-probe"
        )
    }

    func testPromptAnchorAuditIgnoresUserPromptText() {
        let tokens = HarnPromptAnchorAudit.workspaceAnchorTokens(projectRoot: "/tmp/burin-anchor-leak-probe")
        let metadata: [String: Any] = [
            "request": [
                "messages": [
                    ["role": "user", "content": "Please mention /tmp/burin-anchor-leak-probe in docs."]
                ]
            ],
            "prompt": "Please mention /tmp/burin-anchor-leak-probe in docs."
        ]

        XCTAssertNil(HarnPromptAnchorAudit.firstSystemPromptViolation(metadata: metadata, tokens: tokens))
    }

    func testUserVisibleMetadataPropagation() {
        var trace = PipelineTrace()
        trace.startPhase(name: "chat")
        trace.startSpan(
            callId: "vis1", kind: .llm, name: "llm_call", script: "chat",
            metadata: ["user_visible": true, "model": "test-model"]
        )

        // Simulate streaming progress
        trace.updateSpanProgress(callId: "vis1", delta: "Hello ", accumulatedTokens: 1)
        trace.updateSpanProgress(callId: "vis1", delta: "world", accumulatedTokens: 2)

        trace.endSpan(
            callId: "vis1", durationMs: 500, status: "ok",
            metadata: ["input_tokens": 10, "output_tokens": 5]
        )
        trace.endPhase(name: "chat", success: true)

        // user_visible should be preserved through the span lifecycle
        let event = trace.steps[0].events[0]
        XCTAssertEqual(event.metadata["user_visible"] as? Bool, true)
        XCTAssertEqual(event.streamingText, "Hello world")
        XCTAssertEqual(event.status, .succeeded)
    }

    func testNonVisibleSpanLacksUserVisibleMetadata() {
        var trace = PipelineTrace()
        trace.startPhase(name: "classify")
        trace.startSpan(
            callId: "int1", kind: .llm, name: "llm_call", script: "pipeline",
            metadata: ["model": "small"]
        )
        trace.endSpan(callId: "int1", durationMs: 200, status: "ok", metadata: [:])
        trace.endPhase(name: "classify", success: true)

        let event = trace.steps[0].events[0]
        XCTAssertNil(event.metadata["user_visible"] as? Bool)
    }

    func testTotalDuration() {
        var trace = PipelineTrace()
        trace.startPhase(name: "p1")
        trace.endPhase(name: "p1", success: true)
        XCTAssertGreaterThanOrEqual(trace.totalDuration, 0)
    }
}

// MARK: - Capturing delegate

private final class CapturingDelegate: AgentDelegate {
    private struct State {
        var progressUpdates: [AgentProgress] = []
        var warnings: [String] = []
    }
    private let state = MutexBox(initialState: State())

    var progressUpdates: [AgentProgress] { state.withLock { $0.progressUpdates } }
    var warnings: [String] { state.withLock { $0.warnings } }

    func agentDidUpdateProgress(_ progress: AgentProgress) {
        state.withLock { $0.progressUpdates.append(progress) }
    }

    func agentDidReceiveWarning(_ message: String) {
        state.withLock { $0.warnings.append(message) }
    }
}
