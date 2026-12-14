//
//  HarnAgentEventIterationEndTests.swift
//  BurinCoreTests
//
//  iteration_end used to drop iteration_info and then hard-code trace status
//  "ok". A provider_failure that never dispatched must record as an error,
//  not "Succeeded · 0ms".
//

import XCTest
@testable import BurinCore

final class HarnAgentEventIterationEndTests: XCTestCase {
    func testPrivacyRuleSurvivesTheCanonicalIterationAndTraceProjection() throws {
        for rule in [ACPValue.string("inference_boundary.any_hosted"), .null, .int(1)] {
            let event = try XCTUnwrap(HarnAgentEventParams(.object([
                "sessionId": .string("privacy-session"),
                "kind": .string("iteration_end"),
                "iteration": .int(0),
                "iterationInfo": .object(["inference_boundary_rule": rule])
            ])))
            XCTAssertEqual(event.iterationEndInfo?.inferenceBoundaryRule, rule.stringValue)
            XCTAssertEqual(event.traceMetadata["inference_boundary_rule"] as? String, rule.stringValue)
        }
        XCTAssertNil(iterationEnd(durationMs: 40).traceMetadata["inference_boundary_rule"])
    }

    func testTheEnvelopeOwnsSessionIdentity() throws {
        let canonical: ACPValue = .object([
            "sessionId": .string("canonical-session"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object(["kind": .string("llm_call_start")])
        ])
        XCTAssertEqual(try XCTUnwrap(HarnAgentEventParams(canonical)).sessionId, "canonical-session")
        for malformed in [ACPValue.null, .int(1)] {
            XCTAssertNil(HarnAgentEventParams(.object([
                "sessionId": malformed,
                "kind": .string("iteration_start"),
                "iteration": .int(0)
            ])))
        }
        XCTAssertNil(HarnAgentEventParams(.object(["kind": .string("iteration_start"), "iteration": .int(0)])))
    }

    private func iterationEnd(
        skipReason: String? = nil,
        providerError: String? = nil,
        durationMs: Int? = nil,
        responseMs: Int? = nil
    ) -> HarnAgentEventParams {
        var info: [String: ACPValue] = [:]
        if let skipReason { info["skip_reason"] = .string(skipReason) }
        if let providerError {
            info["provider_error"] = .object(["message": .string(providerError)])
        }
        if let durationMs { info["duration_ms"] = .int(durationMs) }
        if let responseMs { info["response_ms"] = .int(responseMs) }
        return HarnAgentEventParams(.object([
            "sessionId": .string("s1"),
            "kind": .string("iteration_end"),
            "iteration": .int(1),
            "iterationInfo": .object(info)
        ]))!
    }

    func testASuccessfulIterationEndStaysOk() {
        let event = iterationEnd(durationMs: 40)
        XCTAssertEqual(event.traceCallStatus, "ok")
        XCTAssertEqual(event.traceDurationMs, 40)
        XCTAssertNil(event.traceMetadata["error"])
    }

    func testProviderFailureIsAnErrorEvenWhenDurationIsZero() {
        let event = iterationEnd(
            skipReason: "provider_failure",
            providerError: "Missing API key: set OPENAI_API_KEY"
        )

        XCTAssertEqual(event.traceCallStatus, "error")
        XCTAssertEqual(event.traceDurationMs, 0)
        XCTAssertEqual(event.traceMetadata["skip_reason"] as? String, "provider_failure")
        XCTAssertEqual(
            event.traceMetadata["error"] as? String,
            "Missing API key: set OPENAI_API_KEY"
        )
        XCTAssertTrue(event.iterationEndInfo?.isProviderFailure == true)
    }

    func testDurationFallsBackToIterationInfoResponseMs() {
        let event = iterationEnd(responseMs: 1_250)
        XCTAssertEqual(event.traceDurationMs, 1_250)
    }

    func testTheBridgeRecordsAFailedProviderIteration() {
        let event = iterationEnd(
            skipReason: "provider_failure",
            providerError: "No LLM providers configured"
        )
        let bridge = HarnPipelineBridge(agentDelegate: nil)
        bridge.recordCallStart(
            callId: event.traceCallId,
            callType: "llm",
            name: "agent_iteration",
            script: nil,
            metadata: event.traceMetadata
        )
        bridge.recordCallEnd(
            callId: event.traceCallId,
            callType: "llm",
            name: "agent_iteration",
            script: nil,
            durationMs: event.traceDurationMs,
            status: event.traceCallStatus,
            metadata: event.traceMetadata
        )

        let span = bridge.trace.steps[0].events[0]
        XCTAssertEqual(span.status, .failed)
        XCTAssertTrue(span.isError)
        XCTAssertEqual(bridge.trace.lastProviderFailureMessage, "No LLM providers configured")
    }

    func testASucceededZeroMsSpanIsNotAProviderFailure() {
        var trace = PipelineTrace()
        trace.startPhase(name: "turn")
        trace.startSpan(callId: "c1", kind: .llm, name: "agent_iteration", script: nil, metadata: [:])
        trace.endSpan(callId: "c1", durationMs: 0, status: "ok", metadata: [:])
        XCTAssertNil(trace.lastProviderFailureMessage)
    }
}
