//
//  HarnReviewActivityTests.swift
//  BurinCoreTests
//
//  bc#6934: Harn's end-of-turn review — the reserved terminal verifier and the
//  completion judge — projected onto one typed phase the IDE can render.
//  Before this the window was invisible and `AgentPhase.verifying` was
//  unreachable.
//

import XCTest
@testable import BurinCore

final class HarnReviewActivityTests: XCTestCase {
    private func agentEvent(_ fields: [String: ACPValue]) -> HarnAgentEventParams? {
        HarnAgentEventParams(.object(fields.merging(["sessionId": .string("s1")]) { $1 }))
    }

    /// bc#6934: the verifier's whole lifecycle rides one kind and is
    /// discriminated by `phase`. The emitter overwrites a payload `kind` with
    /// the event name, so this fixture carries the colliding field on purpose:
    /// a projection that read `kind` would learn nothing from it.
    func testHarnAgentEventProjectsVerifierWindowFromPhase() {
        func review(_ phase: String, extra: [String: ACPValue] = [:]) -> HarnReviewActivity? {
            var event: [String: ACPValue] = [
                "kind": .string("reserved_terminal_verify"),
                "phase": .string(phase)
            ]
            event.merge(extra) { _, new in new }
            return agentEvent(event)?.reviewActivity
        }

        XCTAssertEqual(review("verify_started")?.phase, .started)
        XCTAssertEqual(review("verify_started")?.stage, .verifier)
        XCTAssertEqual(review("verify_passed")?.phase, .passed)
        XCTAssertEqual(review("grant")?.phase, .retrying)

        let failed = review("verify_failed", extra: [
            "terminal_status": .string("completion_unverified")
        ])
        XCTAssertEqual(failed?.phase, .failed)
        XCTAssertEqual(failed?.detail, "completion_unverified")
    }

    /// Falsifier for the fail-closed branch. A phase this client predates must
    /// report nothing rather than be coerced into one of today's four: a wrong
    /// `started` would strand the IDE in "Verifying" forever, which is a worse
    /// version of the bug bc#6934 exists to fix.
    func testHarnAgentEventRefusesToGuessAnUnknownVerifierPhase() {
        let unknown = agentEvent([
            "kind": .string("reserved_terminal_verify"),
            "phase": .string("verify_deferred")
        ])
        // Assert the event parsed at all first: without this the nil below is
        // satisfied by a fixture that never decoded, and the test would stay
        // green if the projection started guessing.
        XCTAssertNotNil(unknown, "fixture must decode as an agent event")
        XCTAssertNil(unknown?.reviewActivity)

        let phaseless = agentEvent(["kind": .string("reserved_terminal_verify")])
        XCTAssertNotNil(phaseless, "fixture must decode as an agent event")
        XCTAssertNil(phaseless?.reviewActivity)
    }

    /// A judge `continue` vetoed the finish and sent the agent back. Reporting
    /// that as a pass would tell the user the opposite of what happened, and a
    /// deterministic verdict costs no wall clock so it opens no window at all.
    func testHarnAgentEventProjectsJudgeVerdictsByMeaningAndCost() {
        func review(_ fields: [String: ACPValue]) -> HarnReviewActivity? {
            var event: [String: ACPValue] = [
                "kind": .string("judge_decision"),
                "iteration": .int(2),
                "reasoning": .string(""),
                "nextStep": .null,
                "judgeDurationMs": .int(10),
                "source": .null,
                "trigger": .null,
                "reason": .null,
                "confirm": .null,
                "convertedFrom": .null,
                "escalationRecommended": .null,
                "escalationTarget": .null,
                "judgeVerdict": .null,
                "override": .null,
                "gapClass": .null,
                "judgeOutcome": .null,
                "terminalEvidencePreserved": .null,
                "requirementReport": .null
            ]
            event.merge(fields) { _, new in new }
            return agentEvent(event)?.reviewActivity
        }

        let veto = review([
            "verdict": .string("continue"),
            "source": .string("model"),
            "nextStep": .string("run the failing test")
        ])
        XCTAssertEqual(veto?.stage, .judge)
        XCTAssertEqual(veto?.phase, .retrying)
        XCTAssertEqual(veto?.detail, "run the failing test")

        XCTAssertEqual(review(["verdict": .string("done")])?.phase, .passed)

        XCTAssertNil(
            review(["verdict": .string("continue"), "source": .string("deterministic")]),
            "a $0 structural verdict is not a window the user waited through"
        )
    }

}
