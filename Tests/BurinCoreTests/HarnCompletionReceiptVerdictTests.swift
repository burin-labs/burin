import Foundation
import XCTest
@testable import BurinCore

/// The IDE reads the completion gate's receipt the way headless and the TUI
/// do (bc#9547). The case table in `spec/completion-receipt-verdicts.json` is
/// the contract; the Rust reader runs the same table.
final class HarnCompletionReceiptVerdictTests: XCTestCase {
    func testIDEReadsEveryReceiptTheWayTheSharedTableSays() throws {
        let cases = try Self.table()
        XCTAssertFalse(cases.isEmpty, "the table must not be empty")
        for testCase in cases {
            let name = testCase["name"]?.stringValue ?? "?"
            let receipt = try XCTUnwrap(testCase["receipt"]?.objectValue, name)
            let verdict = HarnCompletionReceiptVerdict(receipt: receipt)
            XCTAssertEqual(verdict?.completion.rawValue, testCase["completion"]?.stringValue, name)
            XCTAssertEqual(verdict?.workLanded, testCase["work_landed"]?.boolValue, name)
            XCTAssertEqual(verdict?.rejected, testCase["rejected"]?.boolValue, name)
            XCTAssertEqual(verdict?.stopDecisionReported, testCase["stop_reported"]?.boolValue, name)
            if testCase["stop_reported"]?.boolValue == false {
                XCTAssertEqual(
                    HarnNaturalTurnEnd(receipt: verdict),
                    .notFinished(HarnNaturalTurnEnd.unreportedDecisionMessage), name
                )
            }
        }
    }

    /// The repository's commit checks could not run: the turn ended naturally,
    /// and the IDE still says nothing verified the changes.
    func testAnUnmeasuredCommitCheckReadsUnverified() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(Self.receiptEvent(reason: "required_checks_unmeasured")))
        XCTAssertEqual(
            HarnNaturalTurnEnd(receipt: event.completionReceipt),
            .notFinished(HarnNaturalTurnEnd.notFinishedMessage)
        )
    }

    /// The repository's commit checks refused the change: not finished.
    func testARefusedCommitCheckReadsNotFinished() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(Self.receiptEvent(reason: "required_checks_failed")))
        XCTAssertEqual(
            HarnNaturalTurnEnd(receipt: event.completionReceipt),
            .notFinished(HarnNaturalTurnEnd.notFinishedMessage)
        )
    }

    /// The 0.2.13 guest README edit: the work landed and only a test was
    /// missing, so the turn is done with a caveat, not a failure. Another
    /// `completion_unverified` reason (the negative control) still fails.
    func testAnUncheckableFinishIsDoneWithACaveat() {
        let refused = HarnCompletionReceiptVerdict(completion: .unverified, rejected: true, workLanded: true)
        for reason in ["veto_budget_exhausted", "document_write_without_project_verifier"] {
            let terminal = HarnAgentTerminalOutcome(kind: .completionUnverified, reason: reason, owner: .policy)
            XCTAssertTrue(HarnNaturalTurnEnd.finishedWork(terminal), reason)
            XCTAssertEqual(HarnNaturalTurnEnd(terminal: terminal, receipt: refused), .unchecked, reason)
        }
        let denied = HarnAgentTerminalOutcome(kind: .completionUnverified, reason: "authority_refused", owner: .policy)
        XCTAssertFalse(HarnNaturalTurnEnd.finishedWork(denied))
    }

    /// A run that gave up on a red check used to end as if nothing had checked it.
    func testARunThatEndsOnARedCheckSaysSo() throws {
        let terminal = HarnAgentTerminalOutcome(kind: .completionUnverified, reason: "veto_budget_exhausted", owner: .policy)
        var receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(false)]),
            "gate_passed": .bool(false),
            "failed_check": .string("npm test"),
            "product_session": .object(["any_verification_ran": .bool(true), "saw_write": .bool(true)])
        ]
        XCTAssertEqual(
            HarnNaturalTurnEnd(terminal: terminal, receipt: try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt))),
            .unverified(HarnNaturalTurnEnd.checksFailedMessage)
        )
        receipt["failed_check"] = .string("")
        XCTAssertEqual(
            HarnNaturalTurnEnd(terminal: terminal, receipt: try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt))),
            .unchecked
        )
    }

    /// Negative control: a turn the gate never decided keeps today's completion.
    func testATurnWithNoReceiptStaysCompleted() {
        XCTAssertEqual(HarnNaturalTurnEnd(receipt: nil), .completed)
    }

    func testMalformedCheckpointDoesNotBecomeAnAbsentReceipt() throws {
        let checkpoint: [String: ACPValue] = [
            "schema": .string(harnCompletionReceiptSchema),
            "stop_decision": .object(["accepted": .bool(true)])
        ]
        let verdict = try XCTUnwrap(HarnCompletionReceiptVerdict(checkpoint: checkpoint))
        XCTAssertFalse(verdict.stopDecisionReported)
        XCTAssertEqual(
            HarnNaturalTurnEnd(receipt: verdict),
            .notFinished(HarnNaturalTurnEnd.unreportedDecisionMessage)
        )
    }

    func testRequiredCheckInventoryPreservesAbsenceEmptyAndMalformed() throws {
        var receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(true)]),
            "gate_passed": .bool(true),
            "product_session": .object(["any_verification_ran": .bool(true)])
        ]
        XCTAssertNil(HarnCompletionReceiptVerdict(receipt: receipt)?.requiredChecks)
        receipt["required_checks"] = .array([])
        XCTAssertEqual(HarnCompletionReceiptVerdict(receipt: receipt)?.requiredChecks, [])
        let check = ACPValue.object([
            "name": .string("repository_commit_checks"),
            "observed": .string("disabled"),
            "reason": .string("switched_off")
        ])
        receipt["required_checks"] = .array([check])
        let measured = try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt)?.requiredChecks)
        XCTAssertEqual(measured.map(\.name), ["repository_commit_checks"])
        XCTAssertEqual(measured.map(\.observed), ["disabled"])
        XCTAssertEqual(measured.map(\.reason), ["switched_off"])
        receipt["required_checks"] = .array([check, .object(["name": .string("malformed")])])
        XCTAssertNil(HarnCompletionReceiptVerdict(receipt: receipt)?.requiredChecks)
        receipt["required_checks"] = .string("not an inventory")
        XCTAssertNil(HarnCompletionReceiptVerdict(receipt: receipt)?.requiredChecks)
    }

    /// A protocol refusal remains a refusal even when the turn wrote nothing.
    func testARejectedNoWriteTurnIsNotFinished() throws {
        let receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(false)]),
            "gate_passed": .bool(false),
            "gate_reason": .string("missing_visible_reply"),
            "product_session": .object([
                "any_verification_ran": .bool(false),
                "saw_write": .bool(false)
            ])
        ]
        let verdict = try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt))
        XCTAssertEqual(verdict.completion, .unverified)
        XCTAssertEqual(HarnNaturalTurnEnd(receipt: verdict), .notFinished(HarnNaturalTurnEnd.notFinishedMessage))
    }

    /// A conversational task may be accepted without a verifier or an edit.
    func testAnAcceptedNoWriteTurnStillFinishes() throws {
        let receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(true)]),
            "gate_passed": .bool(true),
            "gate_reason": .string("no_write"),
            "product_session": .object([
                "any_verification_ran": .bool(false),
                "saw_write": .bool(false)
            ])
        ]
        let verdict = try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt))
        XCTAssertEqual(verdict.completion, .unverified)
        XCTAssertEqual(HarnNaturalTurnEnd(receipt: verdict), .completed)
    }

    func testAcceptedUndoWithRedChecksDoesNotBecomeNotFinished() throws {
        let receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(true)]),
            "gate_passed": .bool(false),
            "gate_reason": .string("failed_verification"),
            "product_session": .object([
                "any_verification_ran": .bool(true),
                "saw_write": .bool(true)
            ])
        ]
        let verdict = try XCTUnwrap(HarnCompletionReceiptVerdict(receipt: receipt))
        XCTAssertFalse(verdict.rejected)
        XCTAssertEqual(verdict.completion, .incomplete)
        XCTAssertEqual(
            HarnNaturalTurnEnd(receipt: verdict),
            .unverified("Changes made; the checks that ran did not pass.")
        )
    }

    /// The typed checkpoint as the gate publishes it on `_harn/agentEvent`.
    private static func receiptEvent(reason: String) -> ACPValue {
        .object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("s-9547"),
            "checkpoint": .object([
                "schema": .string(harnCompletionReceiptSchema),
                "session_id": .string("s-9547"),
                "stop_decision": .object(["accepted": .bool(false)]),
                "gate_passed": .bool(false),
                "gate_reason": .string(reason),
                "product_session": .object([
                    "any_verification_ran": .bool(true),
                    "saw_write": .bool(true)
                ])
            ])
        ])
    }

    private static func table() throws -> [[String: ACPValue]] {
        let source = URL(fileURLWithPath: #filePath)
        let root = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("spec/completion-receipt-verdicts.json"))
        let value = try JSONDecoder().decode(ACPValue.self, from: data)
        return (value.objectValue?["cases"]?.arrayValue ?? []).compactMap(\.objectValue)
    }
}
