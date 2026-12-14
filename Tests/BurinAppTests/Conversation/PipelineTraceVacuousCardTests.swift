//
//  PipelineTraceVacuousCardTests.swift
//  BurinAppTests
//
//  The "How the agent worked" card rendered whenever any trace object existed,
//  so a turn could show a card whose entire contents were a label, a 0ms timer
//  and "No activity yet".
//

import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class PipelineTraceVacuousCardTests: XCTestCase {
    /// A span with nothing on it: no duration, no tokens, no model, no error.
    private func hollowSpan(callId: String = "span-1") -> PipelineTrace.SpanEvent {
        PipelineTrace.SpanEvent(
            callId: callId,
            kind: .builtin,
            name: "step",
            script: nil,
            metadata: [:],
            startTime: Date(timeIntervalSince1970: 100),
            status: .running
        )
    }

    private func substantiveSpan() -> PipelineTrace.SpanEvent {
        PipelineTrace.SpanEvent(
            callId: "span-2",
            kind: .llm,
            name: "completion",
            script: nil,
            metadata: [:],
            startTime: Date(timeIntervalSince1970: 100),
            endTime: Date(timeIntervalSince1970: 102),
            status: .succeeded,
            model: "claude-opus-5",
            inputTokens: 900,
            outputTokens: 120,
            durationMs: 2_000
        )
    }

    private func trace(with events: [PipelineTrace.SpanEvent]) -> PipelineTrace {
        var trace = PipelineTrace()
        var step = PipelineTrace.Step(phase: "phase", startTime: Date(timeIntervalSince1970: 100))
        step.events = events
        trace.steps = [step]
        return trace
    }

    func testHollowSpansCarryNoInformation() {
        XCTAssertFalse(PipelineTracePresentation.carriesInformation(hollowSpan()))
    }

    func testASpanWithRealMeasurementsCarriesInformation() {
        XCTAssertTrue(PipelineTracePresentation.carriesInformation(substantiveSpan()))
    }

    /// The reported render: nothing but labels and zeroes.
    func testCardIsSuppressedWhenEverySpanIsHollow() {
        XCTAssertFalse(
            PipelineTracePresentation.hasReportableContent(
                for: trace(with: [hollowSpan(), hollowSpan(callId: "span-b")]),
                transcriptStore: nil
            )
        )
    }

    /// ...and an entirely empty trace, which is the same thing with no rows.
    func testCardIsSuppressedForAnEmptyTrace() {
        XCTAssertFalse(
            PipelineTracePresentation.hasReportableContent(for: PipelineTrace(), transcriptStore: nil)
        )
    }

    /// A run-log path is a debug affordance. On its own it gave the card a
    /// reason to exist while having nothing to say about the turn.
    func testARunRecordAloneNoLongerRendersACard() {
        var trace = PipelineTrace()
        trace.runRecord = PipelineTrace.RunRecordMetadata(
            workflow: "agent-loop",
            path: "run.jsonl",
            absolutePath: "/tmp/run.jsonl",
            status: "completed"
        )
        XCTAssertFalse(PipelineTracePresentation.hasReportableContent(for: trace, transcriptStore: nil))
    }

    /// The other half of the claim: real traces still render. Without this the
    /// suppression test would pass just as well on a card that never appears.
    func testCardStillRendersWhenASpanHasSubstance() throws {
        let trace = trace(with: [substantiveSpan()])
        XCTAssertTrue(PipelineTracePresentation.hasReportableContent(for: trace, transcriptStore: nil))

        let texts = try PipelineTraceView(trace: trace, isExpanded: true)
            .inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("How the agent worked"), "real trace stopped rendering: \(texts)")
    }

    func testWarningsAloneStillRenderTheCard() {
        var trace = trace(with: [hollowSpan()])
        trace.warnings = [
            PipelineTrace.WarningMessage(text: "context budget exceeded", source: .pipeline)
        ]
        XCTAssertTrue(PipelineTracePresentation.hasReportableContent(for: trace, transcriptStore: nil))
    }

    func testAHollowTraceRendersNoCardAtAll() throws {
        let view = PipelineTraceView(trace: trace(with: [hollowSpan()]), isExpanded: true)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(texts.contains("How the agent worked"), "vacuous card still rendered: \(texts)")
        XCTAssertFalse(texts.contains("No activity yet"), "vacuous card still rendered: \(texts)")
    }
}
