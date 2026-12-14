//
//  TraceMetaRowVocabularyTests.swift
//  BurinAppTests
//
//  #6632 item 3: the span detail grid used to print the raw Harn call id,
//  elided to 12 characters. `HarnAgentEventParams.traceCallId` is
//  `agent-loop:<session>:<iteration>` and "agent-loop:" is 11 characters, so the
//  elision landed one character into the session id and the panel read
//  "Call agent-loop:u".
//

import BurinCore
import XCTest
@testable import BurinApp

final class TraceMetaRowVocabularyTests: XCTestCase {
    func testPrivacyRuleIsVisibleOnlyWhenTheRuntimeReportedOne() {
        var span = agentLoopSpan()
        XCTAssertFalse(spanMetaRows(span).contains { $0.label == "Privacy rule" })
        span.metadata["inference_boundary_rule"] = "inference_boundary.any_hosted"
        XCTAssertEqual(spanMetaRows(span).first { $0.label == "Privacy rule" }?.value,
                       "inference_boundary.any_hosted")
    }

    /// A model turn as the agent loop reports it, call id and all.
    private func agentLoopSpan(
        callId: String = "agent-loop:u7f31c0a2-9d44-4b1e-8c05-2a6f5e13ab90:2",
        iteration: Int = 2
    ) -> PipelineTrace.SpanEvent {
        PipelineTrace.SpanEvent(
            callId: callId,
            kind: .llm,
            name: "completion",
            script: nil,
            metadata: ["iteration": iteration],
            startTime: Date(timeIntervalSince1970: 100),
            endTime: Date(timeIntervalSince1970: 102),
            status: .succeeded,
            model: "claude-opus-5",
            inputTokens: 1_200,
            outputTokens: 300,
            durationMs: 2_000
        )
    }

    func testNoMetaRowExposesTheRawCallId() {
        let span = agentLoopSpan()
        let rows = spanMetaRows(span)

        XCTAssertFalse(
            rows.contains { $0.label == "Call" },
            "call-id row is back: \(rows.map(\.label))"
        )
        for row in rows {
            XCTAssertFalse(
                row.value.contains("agent-loop"),
                "\(row.label) leaks the internal call id: \(row.value)"
            )
        }
    }

    /// The one part of the call id a reader can use is the iteration, and the
    /// grid already spells it out.
    func testTurnNumberSurvivesInPlainWords() {
        let rows = spanMetaRows(agentLoopSpan(iteration: 2))
        XCTAssertEqual(rows.first { $0.label == "Turn" }?.value, "3")
    }

    func testGridStillCarriesTheFactsAReaderNeeds() {
        let rows = spanMetaRows(agentLoopSpan())
        let labels = rows.map(\.label)
        for expected in ["Summary", "Model", "Turn", "Status"] {
            XCTAssertTrue(labels.contains(expected), "lost the \(expected) row: \(labels)")
        }
    }
}
