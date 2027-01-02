import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class AccessibilityUITests: XCTestCase {
    func testToolCallGroupRollupNamesGroupStateAndStatus() throws {
        let store = TranscriptStore()
        appendToolCall(store, id: "search-1", name: "search", kind: .search)
        appendToolCall(store, id: "search-2", name: "search", kind: .search)

        let view = AgentToolCallGroupView(store: store, ids: ["search-1", "search-2"])
        let labels = try view.inspect()
            .findAll(ViewType.Button.self)
            .compactMap { try? $0.accessibilityLabel().string() }
        let values = try view.inspect()
            .findAll(ViewType.Button.self)
            .compactMap { try? $0.accessibilityValue().string() }

        XCTAssertTrue(
            labels.contains { $0.hasPrefix("Tool call group: 2 searches") },
            "VoiceOver should hear what the rollup controls; got \(labels)"
        )
        XCTAssertTrue(
            values.contains("Collapsed, Completed"),
            "VoiceOver should hear expansion and lifecycle state; got \(values)"
        )
    }

    func testApprovalRequestRowAccessibilityIncludesRequestRiskAndScope() {
        let request = PermissionApprovalRequest(
            toolName: "edit_file",
            rawArguments: ["path": .string("Sources/App.swift")],
            policyDecision: [
                "reason": .string("Workspace write requires approval"),
                "risk_labels": .array([.string("workspace_write")]),
                "context": .object([
                    "tool_name": .string("edit_file"),
                    "side_effect": .string("workspace_write")
                ])
            ]
        )
        let item = ApprovalQueue.PendingApproval(
            id: "approval-1",
            request: request,
            createdAt: Date(timeIntervalSince1970: 1_000)
        )

        let label = ApprovalRequestAccessibility.label(for: item)

        XCTAssertTrue(label.contains("edit_file: Sources/App.swift"), label)
        XCTAssertTrue(label.contains("Workspace write requires approval"), label)
        XCTAssertTrue(label.contains("workspace_write"), label)
        XCTAssertTrue(label.contains("Tool: edit_file"), label)
        XCTAssertTrue(label.contains("Path: Sources/App.swift"), label)
        XCTAssertEqual(ApprovalRequestAccessibility.value(isSelected: true), "Selected")
        XCTAssertEqual(ApprovalRequestAccessibility.value(isSelected: false), "Not selected")
    }

    /// Under Auto-Review a person sees only what the reviewer declined, so the
    /// card must say why, in the TUI's words. An unanswered review (timeout, no
    /// reviewer) is not a verdict and adds nothing. Decoded from the wire
    /// `session/request_permission` params the bridge hands the queue.
    func testApprovalCardSaysWhyTheCallReachedThePerson() async throws {
        func card(_ policyDecision: [String: ACPValue]) -> PermissionApprovalRequest {
            PermissionApprovalRequest(params: .object([
                "sessionId": .string("s1"),
                "toolCall": .object([
                    "toolCallId": .string("t1"),
                    "title": .string("run"),
                    "rawInput": .object(["command": .string("git push")]),
                    "_meta": .object(["harn": .object(["policyDecision": .object(policyDecision)])])
                ])
            ]))
        }
        func label(_ request: PermissionApprovalRequest) -> String {
            ApprovalRequestAccessibility.label(for: ApprovalQueue.PendingApproval(
                id: "approval-1", request: request, createdAt: Date(timeIntervalSince1970: 1_000)
            ))
        }

        let declined = card([
            "action": .string("ask"),
            "reason": .string("Running commands asks first"),
            "auto_review": .object([
                "approved": .bool(false),
                "reviewer_answered": .bool(true),
                "rationale": .string("The task never asked to push.")
            ])
        ])
        let declineLine = "The reviewer did not approve this: The task never asked to push."
        XCTAssertEqual(declined.heldReason, declineLine)
        XCTAssertTrue(label(declined).contains(declineLine))
        XCTAssertFalse(label(declined).contains("Running commands asks first"), "one reason per card")

        let rawRationale = "  Original reviewer text {raw} 100% %1$@\n"
        let rawDeclined = card([
            "auto_review": .object([
                "approved": .bool(false),
                "reviewer_answered": .bool(true),
                "rationale": .string(rawRationale)
            ])
        ])
        XCTAssertEqual(rawDeclined.heldReason, "The reviewer did not approve this: Original reviewer text {raw} 100% %1$@")
        XCTAssertEqual(rawDeclined.policyDecision["auto_review"]?.objectValue?["rationale"]?.stringValue, rawRationale)

        // The sheet the person sees, fed through the queue the bridge uses.
        let queue = ApprovalQueue()
        await queue.enqueue(declined, id: "approval-1")
        let observer = ApprovalQueueObserver(queue: queue)
        for _ in 0..<100 where observer.pending.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(observer.pending.count, 1)
        let texts = try ApprovalSheetView(observer: observer).inspect()
            .findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(declineLine), "\(texts)")
        XCTAssertFalse(texts.contains { $0.contains("Running commands asks first") }, "\(texts)")

        let unanswered = card([
            "action": .string("ask"),
            "auto_review": .object([
                "approved": .bool(false),
                "reviewer_answered": .bool(false),
                "rationale": .string("")
            ])
        ])
        XCTAssertNil(unanswered.heldReason)
        XCTAssertFalse(label(unanswered).contains("reviewer"))

        let trifecta = card([
            "action": .string("ask"),
            "risk_labels": .array([.string("lethal_trifecta")]),
            "reason": .string("This call could send private data somewhere untrusted.")
        ])
        XCTAssertEqual(trifecta.heldReason, "This call could send private data somewhere untrusted.")
    }

    /// A call to a connected server often has no command, path or address. The
    /// card gives its reason once and claims nothing about what the call does.
    func testCardOfAConnectedCallGivesItsReasonOnceAndClaimsNoEffect() async throws {
        let reason = "Ask mode asks before every call to a connected server."
        for claimed in [nil, "read_only"] as [String?] {
            var decision: [String: ACPValue] = [
                "action": .string("ask"),
                "reason": .string(reason),
                "required_approval": .object(["metadata": .object([
                    "authority": .string("mode"), "mode": .string("ask")
                ])])
            ]
            decision["context"] = claimed.map { .object(["side_effect": .string($0)]) }
            let note = String(repeating: "message ", count: 24) + "last line"
            let request = PermissionApprovalRequest(params: .object([
                "sessionId": .string("s1"),
                "toolCall": .object([
                    "toolCallId": .string("t1"),
                    "title": .string("notes__post_note"),
                    "rawInput": .object(["text": .string(note), "targets": .array([.string("team")])]),
                    "_meta": .object(["harn": .object(["policyDecision": .object(decision)])])
                ])
            ]))
            let queue = ApprovalQueue()
            await queue.enqueue(request, id: "approval-1")
            let observer = ApprovalQueueObserver(queue: queue)
            for _ in 0..<100 where observer.pending.isEmpty {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let texts = try ApprovalSheetView(observer: observer).inspect()
                .findAll(ViewType.Text.self).compactMap { try? $0.string() }
            XCTAssertEqual(texts.filter { $0.contains(reason) }.count, 1, "\(texts)")
            XCTAssertTrue(texts.contains("• MCP: notes.post_note"), "\(texts)")
            XCTAssertTrue(texts.contains { $0.contains(note) && $0.contains("team") }, "\(texts)")
            XCTAssertFalse(texts.contains { $0.contains("Side effect") }, "\(texts)")
            let label = ApprovalRequestAccessibility.label(for: try XCTUnwrap(observer.pending.first))
            XCTAssertTrue(label.contains(note) && label.contains("team"), label)
            XCTAssertEqual(label.components(separatedBy: reason).count, 2, label)
        }
    }

    func testTranscriptAnnouncementsAreCoalesced() {
        let idle = TranscriptAccessibilitySnapshot(
            textEntryCount: 1,
            textLength: 10,
            activitySignature: [],
            isProcessing: false
        )
        let started = TranscriptAccessibilitySnapshot(
            textEntryCount: 1,
            textLength: 10,
            activitySignature: [],
            isProcessing: true
        )
        let toolUpdate = TranscriptAccessibilitySnapshot(
            textEntryCount: 1,
            textLength: 10,
            activitySignature: ["tool:search-1:executing"],
            isProcessing: true
        )
        let textAppend = TranscriptAccessibilitySnapshot(
            textEntryCount: 2,
            textLength: 10,
            activitySignature: ["tool:search-1:executing"],
            isProcessing: true
        )
        let textStream = TranscriptAccessibilitySnapshot(
            textEntryCount: 2,
            textLength: 24,
            activitySignature: ["tool:search-1:executing"],
            isProcessing: true
        )
        let toolLifecycleUpdate = TranscriptAccessibilitySnapshot(
            textEntryCount: 2,
            textLength: 24,
            activitySignature: ["tool:search-1:completed"],
            isProcessing: true
        )
        let idleTextChange = TranscriptAccessibilitySnapshot(
            textEntryCount: 2,
            textLength: 24,
            activitySignature: ["tool:search-1:completed"],
            isProcessing: false
        )

        XCTAssertEqual(
            TranscriptAccessibilityAnnouncements.message(from: idle, to: started),
            "Agent started responding."
        )
        XCTAssertEqual(
            TranscriptAccessibilityAnnouncements.message(from: started, to: toolUpdate),
            "Agent updated tool activity."
        )
        XCTAssertEqual(
            TranscriptAccessibilityAnnouncements.message(from: toolUpdate, to: textAppend),
            "Agent added transcript output."
        )
        XCTAssertEqual(
            TranscriptAccessibilityAnnouncements.message(from: textAppend, to: textStream),
            "Agent added transcript output."
        )
        XCTAssertEqual(
            TranscriptAccessibilityAnnouncements.message(from: textStream, to: toolLifecycleUpdate),
            "Agent updated tool activity."
        )
        XCTAssertNil(TranscriptAccessibilityAnnouncements.message(from: idle, to: idleTextChange))
    }

    private func appendToolCall(
        _ store: TranscriptStore,
        id: String,
        name: String,
        kind: ACPToolKind
    ) {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        store.apply(.beginToolCall(
            toolCallId: id,
            name: name,
            kind: kind,
            lifecycle: .parsing,
            startedAt: startedAt
        ))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(
                kind: kind,
                lifecycle: .completed,
                rawInput: .object(["pattern": .string("accessibility")]),
                totalDurationMs: 120,
                endedAt: startedAt.addingTimeInterval(1)
            )
        ))
    }
}
