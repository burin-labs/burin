import XCTest
import BurinCore
@testable import BurinApp

final class RuntimeFeedbackAdvisoryTests: XCTestCase {

    // MARK: - Classification
    //
    // Every case below reads the typed `feedbackKind` field. The banner-parsing
    // classifier these used to drive is gone with #6684: the emitter no longer
    // writes a wire token into the reader's sentence, so there is nothing left
    // in the prose to recognize.

    func testClassifyPaceCheck() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "pace_check"),
            .paceCheck
        )
    }

    func testClassifyTypedFeedbackEvent() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("feedback_injected"),
            "sessionId": .string("s1"),
            "feedbackKind": .string("decisive_write_required"),
            "content": .string("Stop narrating and author the file.")
        ])))

        XCTAssertEqual(RuntimeFeedbackAdvisoryKind.classify(event: event), .decisiveWrite)
    }

    func testClassifyTypedReliabilityEvent() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("loop_stuck"),
            "sessionId": .string("s1"),
            "action": .string("handoff"),
            "terminal": .bool(true),
            "message": .string("Repeated verify failure.")
        ])))

        XCTAssertEqual(RuntimeFeedbackAdvisoryKind.classify(event: event), .stuckHandoff)
    }

    func testClassifyDecisiveWrite() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "decisive_write_required"),
            .decisiveWrite
        )
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "decisive_write"),
            .decisiveWrite
        )
    }

    func testClassifyRequiredToolNudge() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "required_tool_nudge"),
            .requiredToolNudge
        )
    }

    /// A non-feedback event must not be captured by the feedback classifier,
    /// which is what a prose-matching classifier could get wrong once several
    /// event families render through one banner.
    func testClassifyIgnoresOtherEventFamilies() throws {
        let bodies: [String: [String: ACPValue]] = [
            "budget_exhausted": ["maxIterations": .int(8)],
            "daemon_watchdog_tripped": ["attempts": .int(3), "elapsedMs": .int(9_000)],
            "mcp_auth_required": [
                "server": .string("github"), "resource": .string("https://mcp.example"), "scope": .null
            ]
        ]
        for (rawKind, body) in bodies {
            let event = try XCTUnwrap(HarnAgentEventParams(.object(body.merging([
                "kind": .string(rawKind),
                "sessionId": .string("s1")
            ]) { $1 })))
            XCTAssertNotEqual(
                RuntimeFeedbackAdvisoryKind.classify(event: event),
                .paceCheck,
                "\(rawKind) must not read as mid-turn feedback"
            )
        }
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: nil))
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "  "))
    }

    /// The switch is exact-token, not substring. A kind that merely contains a
    /// known token is a different kind, and guessing at it would give the
    /// reader the wrong icon and label with full confidence.
    func testClassifyRequiresExactFeedbackKindToken() {
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "required_tool_nudge_extra"))
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "decisive"))
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: "user_steering"))
    }

    // MARK: - Reliability primitives (issue #1513)

    func testClassifyReliabilityLoopStuck() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "Agent loop appears stuck: same edit retried 4 times."
            ),
            .loopStuck
        )
    }

    func testClassifyReliabilityStuckEscalationAndHandoff() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "Stuck repair escalated: same verify failure persisted."
            ),
            .stuckEscalation
        )
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "Stuck repair handoff: repeated verify failure."
            ),
            .stuckHandoff
        )
    }

    func testClassifyReliabilityBudgetGuard() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(banner: "Agent budget exhausted"),
            .budgetGuard
        )
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "Agent budget circuit breaker: cost ceiling reached."
            ),
            .budgetGuard
        )
    }

    func testClassifyReliabilityWatchdog() {
        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classifyReliability(banner: "Agent watchdog tripped"),
            .watchdogTripped
        )
    }

    func testClassifyReliabilityIgnoresNudgesAndPlainWarnings() {
        // Pace/decisive nudges are not reliability primitives; ordinary warnings
        // (MCP auth) classify as nil too.
        XCTAssertNil(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "Judge nudged: pace_check: Converge now."
            )
        )
        XCTAssertNil(
            RuntimeFeedbackAdvisoryKind.classifyReliability(
                banner: "MCP authorization required for GitHub."
            )
        )
    }

    func testReliabilityPrimitivePartition() {
        XCTAssertFalse(RuntimeFeedbackAdvisoryKind.paceCheck.isReliabilityPrimitive)
        XCTAssertFalse(RuntimeFeedbackAdvisoryKind.decisiveWrite.isReliabilityPrimitive)
        XCTAssertFalse(RuntimeFeedbackAdvisoryKind.requiredToolNudge.isReliabilityPrimitive)
        XCTAssertTrue(RuntimeFeedbackAdvisoryKind.loopStuck.isReliabilityPrimitive)
        XCTAssertTrue(RuntimeFeedbackAdvisoryKind.stuckEscalation.isReliabilityPrimitive)
        XCTAssertTrue(RuntimeFeedbackAdvisoryKind.stuckHandoff.isReliabilityPrimitive)
        XCTAssertTrue(RuntimeFeedbackAdvisoryKind.budgetGuard.isReliabilityPrimitive)
        XCTAssertTrue(RuntimeFeedbackAdvisoryKind.watchdogTripped.isReliabilityPrimitive)
    }

    func testReliabilityAndNudgeClassifiersAreDisjoint() throws {
        // The two classifiers ask different questions of different inputs now:
        // reliability still reads a banner (those events have no equivalent of
        // `feedbackKind`), feedback reads the typed field. Neither may answer
        // for the other's events.
        let loopStuck = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("loop_stuck"),
            "sessionId": .string("s1"),
            "message": .string("Repeated verify failure.")
        ])))
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classify(feedbackKind: loopStuck.feedbackKind))

        // The mid-turn guidance banner the emitter writes today must not read
        // as a reliability primitive, or a nudge would render as a red alarm.
        let guidance = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("feedback_injected"),
            "sessionId": .string("s1"),
            "feedbackKind": .string("decisive_write"),
            "content": .string("Author the file.")
        ])))
        let banner = try XCTUnwrap(guidance.bannerMessage)
        XCTAssertNil(RuntimeFeedbackAdvisoryKind.classifyReliability(banner: banner))
    }

}
