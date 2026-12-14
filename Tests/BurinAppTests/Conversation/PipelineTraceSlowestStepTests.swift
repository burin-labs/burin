import XCTest
@testable import BurinApp
import BurinCore

final class PipelineTraceSlowestStepTests: XCTestCase {
    func testAZeroMillisecondSpanIsNotTheSlowestStep() {
        let phantom = PipelineTrace.SpanEvent(
            callId: "dead",
            kind: .llm,
            name: "agent_iteration",
            script: nil,
            metadata: ["iteration": 1],
            durationMs: 0,
            isError: true
        )
        XCTAssertNil(PipelineTracePresentation.slowestReportableStep(in: [phantom]))
    }

    func testARealDurationWinsOverAZeroMillisecondFailure() {
        let phantom = PipelineTrace.SpanEvent(
            callId: "dead",
            kind: .llm,
            name: "agent_iteration",
            script: nil,
            metadata: [:],
            durationMs: 0,
            isError: true
        )
        let real = PipelineTrace.SpanEvent(
            callId: "tool",
            kind: .tool,
            name: "read_file",
            script: nil,
            metadata: [:],
            durationMs: 40
        )
        let slowest = PipelineTracePresentation.slowestReportableStep(in: [phantom, real])
        XCTAssertEqual(slowest?.callId, "tool")
    }
}
