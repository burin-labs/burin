//
//  WorkflowNotificationModels.swift
//  burin
//
//  Shared notification payloads for resumable workflow sessions.
//

import BurinCore
import Foundation

enum WorkflowNotificationKind: String, CaseIterable, Equatable, Sendable {
    case completed
    case failed
    case authNeeded = "auth_needed"
    case approvalNeeded = "approval_needed"
    case handoff
    case dlq
    case catchup
    case resumed

    var label: String {
        switch self {
        case .completed:
            return String(localized: "Completed")
        case .failed:
            return String(localized: "Failed")
        case .authNeeded:
            return String(localized: "Auth needed")
        case .approvalNeeded:
            return String(localized: "Approval needed")
        case .handoff:
            return String(localized: "Handoff")
        case .dlq:
            return String(localized: "Dead-lettered")
        case .catchup:
            return String(localized: "Catch-up")
        case .resumed:
            return String(localized: "Resumed")
        }
    }

    var requiresAttention: Bool {
        switch self {
        case .completed, .resumed:
            return false
        case .failed, .authNeeded, .approvalNeeded, .handoff, .dlq, .catchup:
            return true
        }
    }

    /// The shared turn-lifecycle event this workflow notification is gated by,
    /// so `NotificationSettings.shouldNotify` — the one owner of the decision —
    /// applies instead of a second copy of the policy living here.
    ///
    /// Kinds that park a workflow on the user (auth, approval, persona handoff)
    /// map onto `.needsInput`, the one exemption the settings model defines:
    /// `shouldNotify` never focus-suppresses it, because the user must act even
    /// while looking at the window. Run failures, dead-lettered events, and
    /// missed triggers are `.failed` — review-worthy, but still focus-gated.
    /// Completed and resumed runs are `.turnComplete`. No kind is exempt from
    /// the master switch or the desktop channel.
    var notificationEvent: NotificationEvent {
        switch self {
        case .completed, .resumed:
            return .turnComplete
        case .failed, .dlq, .catchup:
            return .failed
        case .authNeeded, .approvalNeeded, .handoff:
            return .needsInput
        }
    }
}

struct WorkflowNotificationPayload: Identifiable, Equatable, Sendable {
    let id: String
    let kind: WorkflowNotificationKind
    let title: String
    let detail: String?
    let workflowID: String?
    let triggerID: String?
    let eventID: String?
    let transcriptID: String?
    let resourceURL: String?
    let requiredAction: String?
    let occurredAt: Date?
    let allowsReplay: Bool
    let allowsDrop: Bool
    /// What the workflow returned, for the few readers who want it verbatim.
    var rawResult: String?

    var actionNames: [String] {
        [
            allowsReplay ? "replay" : nil,
            allowsDrop ? "drop" : nil
        ].compactMap { $0 }
    }

    var appNotificationKind: AppNotification.Kind {
        switch kind {
        case .completed, .resumed:
            return .success
        case .failed, .dlq:
            return .error
        case .authNeeded, .approvalNeeded, .handoff, .catchup:
            return .warning
        }
    }

    var appDetail: String? {
        var lines: [String] = []
        if let detail, !detail.isEmpty {
            lines.append(detail)
        }
        if let workflowID {
            lines.append("Workflow: \(workflowID)")
        }
        if let triggerID {
            lines.append("Trigger: \(triggerID)")
        }
        if let eventID {
            lines.append("Event: \(eventID)")
        }
        if let transcriptID {
            lines.append("Transcript: \(transcriptID)")
        }
        if let resourceURL {
            lines.append("Resource: \(resourceURL)")
        }
        if let requiredAction {
            lines.append("Required action: \(requiredAction)")
        }
        let actions = actionNames
        if !actions.isEmpty {
            lines.append("Available actions: \(actions.joined(separator: ", "))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

extension WorkflowNotificationPayload {
    static func run(_ run: HarnDispatchRun) -> WorkflowNotificationPayload? {
        let status = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind: WorkflowNotificationKind
        if ["succeeded", "success", "ok", "completed", "dispatched"].contains(status) {
            kind = .completed
        } else if ["failed", "error", "timeout", "timed_out", "cancelled", "canceled"].contains(status) {
            kind = .failed
        } else {
            return nil
        }

        return WorkflowNotificationPayload(
            id: "run:\(run.eventId):\(kind.rawValue)",
            kind: kind,
            title: kind == .completed
                ? "Workflow completed: \(run.triggerId)"
                : "Workflow failed: \(run.triggerId)",
            detail: run.error ?? run.readableResult,
            workflowID: run.triggerId,
            triggerID: run.triggerId,
            eventID: run.eventId,
            transcriptID: nil,
            resourceURL: resourceURL(from: run.resultSummary),
            requiredAction: kind == .failed
                ? "Open the run transcript, inspect the error, then replay when fixed."
                : nil,
            occurredAt: run.occurredAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
            allowsReplay: kind == .failed,
            allowsDrop: false,
            rawResult: run.resultSummary == run.readableResult ? nil : run.resultSummary
        )
    }

    static func dlq(_ entry: HarnDlqEntry) -> WorkflowNotificationPayload {
        WorkflowNotificationPayload(
            id: "dlq:\(entry.id)",
            kind: .dlq,
            title: "Workflow event dead-lettered: \(entry.triggerId)",
            detail: entry.error,
            workflowID: entry.triggerId,
            triggerID: entry.triggerId,
            eventID: entry.eventId,
            transcriptID: nil,
            resourceURL: resourceURL(from: entry.payloadPretty) ?? resourceURL(from: entry.eventPretty),
            requiredAction: "Review the payload and either replay the event or drop it from the DLQ.",
            occurredAt: entry.receivedAt.flatMap { ISO8601DateFormatter().date(from: $0) },
            allowsReplay: true,
            allowsDrop: true
        )
    }

    static func hitl(_ request: HitlRequestSummary) -> WorkflowNotificationPayload {
        let kind: WorkflowNotificationKind = request.kind == .question ? .authNeeded : .approvalNeeded
        return WorkflowNotificationPayload(
            id: "hitl:\(request.id)",
            kind: kind,
            title: "\(request.kindTitle): \(request.title)",
            detail: request.context,
            workflowID: request.traceID,
            triggerID: nil,
            eventID: request.requestID,
            transcriptID: request.traceID,
            resourceURL: resourceURL(from: request.rawPayload),
            requiredAction: requiredAction(for: request),
            occurredAt: request.requestedAt,
            allowsReplay: false,
            allowsDrop: false
        )
    }

    static func handoff(_ request: HandoffRequestSummary) -> WorkflowNotificationPayload {
        WorkflowNotificationPayload(
            id: "handoff:\(request.id)",
            kind: .handoff,
            title: "\(request.status.label) handoff: \(request.title)",
            detail: request.task.isEmpty ? request.reason : request.task,
            workflowID: request.handoff.parentRunID,
            triggerID: nil,
            eventID: request.id,
            transcriptID: request.handoff.parentRunID,
            resourceURL: request.sourceReceipts.first.flatMap(resourceURL(from:)),
            requiredAction: "Accept, reject, clarify, reassign, or convert this persona handoff.",
            occurredAt: request.event.createdAt,
            allowsReplay: false,
            allowsDrop: false
        )
    }

    static func catchup(_ envelope: HarnStrandedEnvelope) -> WorkflowNotificationPayload {
        WorkflowNotificationPayload(
            id: "catchup:\(envelope.eventId)",
            kind: .catchup,
            title: "Missed workflow trigger: \(envelope.triggerId ?? envelope.provider)",
            detail: """
            Received \(envelope.timestampText). \
            The laptop or orchestrator may have been offline before this event was claimed.
            """,
            workflowID: envelope.triggerId,
            triggerID: envelope.triggerId,
            eventID: envelope.eventId,
            transcriptID: nil,
            resourceURL: resourceURL(from: envelope.rawJSON),
            requiredAction: "Review the missed trigger. Replay only if the external event is still safe to process.",
            occurredAt: envelope.receivedAt.flatMap { ISO8601DateFormatter().date(from: $0) },
            allowsReplay: true,
            allowsDrop: false
        )
    }

    private static func requiredAction(for request: HitlRequestSummary) -> String {
        switch request.kind {
        case .question:
            return "Answer the workflow question so the session can continue."
        case .approval:
            return "Approve or deny the workflow action."
        case .dualControl:
            return "Provide the next required approval for the dual-control workflow."
        case .escalation:
            return "Resolve or escalate the blocked workflow session."
        }
    }

    private static func resourceURL(from text: String?) -> String? {
        guard let text else { return nil }
        let pattern = #"https?://[^\s"'<>]+"#
        guard
            let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
            let range = Range(match.range, in: text)
        else {
            return nil
        }
        return String(text[range])
    }

    private static func resourceURL(from receipt: AgentHandoffReceiptLink) -> String? {
        if let href = receipt.href, !href.isEmpty {
            return href
        }
        if let path = receipt.path, !path.isEmpty {
            return path
        }
        return resourceURL(from: receipt.displayText)
    }
}
