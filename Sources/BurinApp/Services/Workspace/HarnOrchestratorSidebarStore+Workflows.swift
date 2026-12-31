//
//  HarnOrchestratorSidebarStore+Workflows.swift
//  burin
//
//  HITL responses, persona-handoff actions, the workflow-notification
//  fan-out, and the NotificationCenter observers that feed both surfaces
//  in real time.
//

import AppKit
import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    func submitHitlResponse(
        request: HitlRequestSummary,
        action: HitlResponseAction
    ) async {
        guard let projectRoot else {
            notificationManager.addNotification(.error("No workspace is open for this HITL request."))
            return
        }

        let removedRequest = hitlRequestsByID.removeValue(forKey: request.id)
        refreshHitlRequests()
        refreshWorkflowNotifications(publishNew: false)
        respondingHitlRequestIDs.insert(request.id)
        defer { respondingHitlRequestIDs.remove(request.id) }

        guard let binaryPath = binaryResolver(projectRoot) else {
            restoreHitlRequestIfNeeded(removedRequest)
            notificationManager.addNotification(.error("No Harn binary found for HITL response delivery."))
            return
        }

        let reviewer = reviewerProvider()
        let payload = request.responsePayload(for: action, reviewer: reviewer)

        do {
            try await hitlClient.sendResponse(
                payload,
                binaryPath: binaryPath,
                projectRoot: projectRoot,
                environment: environmentProvider(projectRoot)
            )
        } catch {
            restoreHitlRequestIfNeeded(removedRequest)
            notificationManager.addNotification(
                .error("Failed to respond to HITL request", detail: error.localizedDescription)
            )
        }
    }

    func recordHandoffAction(
        request: HandoffRequestSummary,
        kind: PersonaHandoffActionKind,
        note: String? = nil,
        reassignedTarget: String? = nil,
        downstreamReceipt: AgentHandoffReceiptLink? = nil
    ) {
        let record = PersonaHandoffActionRecord(
            handoffID: request.id,
            kind: kind,
            actor: reviewerProvider(),
            note: note,
            reassignedTarget: reassignedTarget,
            downstreamReceipt: downstreamReceipt
        )
        do {
            try handoffActionStore?.append(record)
            handoffActionsByID[record.handoffID] = record
            refreshHandoffRequests()
            refreshWorkflowNotifications(publishNew: false)
        } catch {
            notificationManager.addNotification(
                .error("Failed to persist handoff action", detail: error.localizedDescription)
            )
        }
    }

    func dismissWorkflowNotification(id: String) {
        dismissedWorkflowNotificationIDs.insert(id)
        workflowNotifications.removeAll { $0.id == id }
    }

    /// Requests that need an answer.
    var waitingRequestCount: Int { hitlRequests.count + pendingHandoffCount }

    /// Every request also raises a notification. The Inbox lists the request
    /// itself, so it leaves that copy out.
    var inboxNotifications: [WorkflowNotificationPayload] {
        let listed = Set(hitlRequests.map { WorkflowNotificationPayload.hitl($0).id }
            + handoffRequests.map { WorkflowNotificationPayload.handoff($0).id })
        return workflowNotifications.filter { !listed.contains($0.id) }
    }

    var inboxCount: Int { waitingRequestCount + inboxNotifications.count }

    var inboxAccessibilityLabel: String {
        String(localized: "Inbox, requests: \(waitingRequestCount), notifications: \(inboxNotifications.count)")
    }

    func replay(notification: WorkflowNotificationPayload) async {
        guard let eventID = notification.eventID else { return }
        await replay(eventID: eventID)
    }

    func drop(notification: WorkflowNotificationPayload) async {
        if notification.id.hasPrefix("dlq:") {
            let entryID = String(notification.id.dropFirst("dlq:".count))
            if let entry = dlqEntries.first(where: { $0.id == entryID }) {
                await discard(entry: entry)
            } else {
                dismissWorkflowNotification(id: notification.id)
            }
        } else {
            dismissWorkflowNotification(id: notification.id)
        }
    }

    /// Apply an incoming HITL request, after the Sendable payload has been
    /// extracted off the non-Sendable `Notification` by the observer block.
    func handleIncomingHitlRequest(projectRoot root: String?, request: HitlRequestSummary?) {
        guard let root, let request, root == projectRoot else { return }

        hitlRequestsByID[request.id] = request
        refreshHitlRequests()
        refreshWorkflowNotifications(publishNew: true)
    }

    /// Apply an incoming handoff event, after the Sendable payload has been
    /// extracted off the non-Sendable `Notification` by the observer block.
    func handleIncomingHandoffEvent(projectRoot root: String?, event: HandoffEventEntry?) {
        guard let root, let event, root == projectRoot else { return }

        handoffEventsByID[event.handoff.id] = event
        refreshHandoffRequests()
        refreshWorkflowNotifications(publishNew: true)
    }

    func refreshHitlRequests() {
        hitlRequests = hitlRequestsByID.values.sorted(by: {
            ($0.requestedAt ?? .distantPast) > ($1.requestedAt ?? .distantPast)
        })
    }

    func refreshHandoffRequests(now: Date = Date()) {
        handoffRequests = PersonaHandoffInboxFilter(
            reviewer: reviewerProvider(),
            currentPersona: nil,
            now: now
        )
        .visible(
            events: Array(handoffEventsByID.values),
            latestActions: handoffActionsByID
        )
    }

    func restoreHitlRequestIfNeeded(_ request: HitlRequestSummary?) {
        guard let request else { return }
        hitlRequestsByID[request.id] = request
        refreshHitlRequests()
        refreshWorkflowNotifications(publishNew: false)
    }

    func refreshWorkflowNotifications(publishNew: Bool) {
        let payloads = Self.workflowNotificationPayloads(
            runs: runs,
            dlqEntries: dlqEntries,
            strandedEnvelopes: strandedEnvelopes,
            hitlRequests: hitlRequests,
            handoffRequests: handoffRequests
        ).filter { !dismissedWorkflowNotificationIDs.contains($0.id) }
        workflowNotifications = payloads

        guard publishNew else { return }
        for payload in payloads where !emittedWorkflowNotificationIDs.contains(payload.id) {
            emittedWorkflowNotificationIDs.insert(payload.id)
            notificationManager.addWorkflowNotification(
                payload,
                isActive: NSApplication.shared.isActive
            )
        }
    }
}
