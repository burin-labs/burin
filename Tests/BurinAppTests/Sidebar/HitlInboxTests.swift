import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class HitlInboxTests: XCTestCase {
    func testNDJSONDecoderParsesAllFourRequestKinds() throws {
        let ndjson = """
        {"request_id":"hitl_question_1","kind":"question","trace_id":"trace-q","requested_at":"2026-04-19T20:00:00Z","payload":{"prompt":"Rename this PR?","default":"no"}}
        {"request_id":"hitl_approval_1","kind":"approval","trace_id":"trace-a","requested_at":"2026-04-19T20:01:00Z","payload":{"action":"Push release branch","detail":{"environment":"prod"},"quorum":1,"reviewers":["riley"]}}
        {"request_id":"hitl_dual_control_1","kind":"dual_control","trace_id":"trace-d","requested_at":"2026-04-19T20:02:00Z","payload":{"n":2,"m":3,"action":"Rotate production credentials","approvers":["alex","casey","sam"]}}
        {"request_id":"hitl_escalation_1","kind":"escalation","trace_id":"trace-e","requested_at":"2026-04-19T20:03:00Z","payload":{"role":"admin","reason":"Need override"}}
        """

        let requests = try HitlPendingDecoder.decodeNDJSON(ndjson)

        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.map(\.kind), [.question, .approval, .dualControl, .escalation])
        XCTAssertEqual(requests[0].title, "Rename this PR?")
        XCTAssertEqual(requests[1].reviewers, ["riley"])
        XCTAssertEqual(requests[2].dualControlThreshold, 2)
        XCTAssertEqual(requests[2].dualControlTotalApprovers, 3)
        XCTAssertEqual(requests[3].escalationRole, "admin")
    }

    func testQuestionRowUsesInlineAnswerControl() {
        let request = makeRequest(kind: .question)

        XCTAssertEqual(request.controlDescriptor, .answer(prompt: "Answer…", submitTitle: "Send"))
    }

    func testApprovalRowUsesApproveAndDenyButtons() {
        let request = makeRequest(kind: .approval)

        XCTAssertEqual(
            request.controlDescriptor,
            .buttons([
                HitlActionDescriptor(title: "Approve", action: .approve, isPrimary: true),
                HitlActionDescriptor(title: "Deny", action: .deny, isPrimary: false)
            ])
        )
    }

    func testDualControlRowUsesApprovalButtonsAndSecondApproverBadge() {
        let request = makeRequest(kind: .dualControl)

        XCTAssertEqual(
            request.controlDescriptor,
            .buttons([
                HitlActionDescriptor(title: "Approve", action: .approve, isPrimary: true),
                HitlActionDescriptor(title: "Deny", action: .deny, isPrimary: false)
            ])
        )
        XCTAssertTrue(request.requiresSecondApprover)
    }

    func testEscalationRowUsesEscalationButtons() {
        let request = makeRequest(kind: .escalation)

        XCTAssertEqual(
            request.controlDescriptor,
            .buttons([
                HitlActionDescriptor(title: "Escalate further", action: .escalateFurther, isPrimary: true),
                HitlActionDescriptor(title: "Resolve", action: .resolve, isPrimary: false)
            ])
        )
    }

    func testEscalationResponsePayloadResolvesWithoutLeavingVMBlocked() {
        let request = makeRequest(kind: .escalation)

        XCTAssertEqual(
            request.responsePayload(for: .resolve, reviewer: "riley"),
            HitlResponsePayload(
                requestID: "hitl_escalation_test",
                answer: nil,
                approved: nil,
                accepted: true,
                reviewer: "riley",
                reason: "Resolved from the IDE HITL inbox."
            )
        )
    }

    private func makeRequest(kind: HitlRequestKind) -> HitlRequestSummary {
        switch kind {
        case .question:
            return HitlRequestSummary(
                id: "hitl_question_test",
                requestID: "hitl_question_test",
                traceID: "trace-q",
                kind: .question,
                agentLabel: "BURIN Agent",
                title: "Rename this PR?",
                context: "Default: no",
                requestedAt: Date(),
                reviewers: [],
                approversOnRecord: [],
                approvalQuorum: nil,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: nil,
                rawPayload: "{}"
            )
        case .approval:
            return HitlRequestSummary(
                id: "hitl_approval_test",
                requestID: "hitl_approval_test",
                traceID: "trace-a",
                kind: .approval,
                agentLabel: "BURIN Agent",
                title: "Push release branch",
                context: "Production deploy",
                requestedAt: Date(),
                reviewers: ["riley"],
                approversOnRecord: [],
                approvalQuorum: 1,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: nil,
                rawPayload: "{}"
            )
        case .dualControl:
            return HitlRequestSummary(
                id: "hitl_dual_test",
                requestID: "hitl_dual_test",
                traceID: "trace-d",
                kind: .dualControl,
                agentLabel: "BURIN Agent",
                title: "Rotate production credentials",
                context: "2-of-3 approval required",
                requestedAt: Date(),
                reviewers: ["alex", "casey", "sam"],
                approversOnRecord: ["alex"],
                approvalQuorum: nil,
                dualControlThreshold: 2,
                dualControlTotalApprovers: 3,
                escalationRole: nil,
                rawPayload: "{}"
            )
        case .escalation:
            return HitlRequestSummary(
                id: "hitl_escalation_test",
                requestID: "hitl_escalation_test",
                traceID: "trace-e",
                kind: .escalation,
                agentLabel: "BURIN Agent",
                title: "Need override",
                context: "Escalate to admin",
                requestedAt: Date(),
                reviewers: [],
                approversOnRecord: [],
                approvalQuorum: nil,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: "admin",
                rawPayload: "{}"
            )
        }
    }
}
