//
//  DashboardViewModel+StartMyDay.swift
//  burin
//

import Foundation
import BurinCore

@MainActor
extension DashboardViewModel {
    @discardableResult
    func importStartMyDayFixtures() -> Bool {
        guard featureFlags.isVisible(.dashboardFixtureImporter) else { return false }
        guard let store, let document else { return false }
        guard document.sections.contains(where: { $0.id == DashboardHomeDefaults.startSectionID }) else {
            errorMessage = String(localized: "Dashboard Start My Day section is missing.")
            return false
        }

        var imported = false
        for card in DashboardStartMyDayFixtures.cards(now: clock()) {
            guard record(
                store: store,
                payload: .upsertCard(sectionID: DashboardHomeDefaults.startSectionID, card: card)
            ) else {
                return false
            }
            imported = true
        }
        return imported
    }

    @discardableResult
    func dismissInboxCard(sectionID: String, cardID: String) -> Bool {
        updateInboxCard(sectionID: sectionID, cardID: cardID) { inbox, now in
            inbox.state = .dismissed
            inbox.dismissedAt = now
            inbox.snoozedUntil = nil
        }
    }

    @discardableResult
    func snoozeInboxCard(sectionID: String, cardID: String, until: Date? = nil) -> Bool {
        updateInboxCard(sectionID: sectionID, cardID: cardID) { inbox, now in
            inbox.state = .snoozed
            inbox.snoozedUntil = until ?? now.addingTimeInterval(Self.defaultInboxSnoozeInterval)
            inbox.dismissedAt = nil
        }
    }

    @discardableResult
    func convertInboxToTask(sectionID: String, cardID: String) -> DashboardCard? {
        guard let store,
              var inboxCard = cardMatching(sectionID: sectionID, cardID: cardID),
              case .inbox(var inbox) = inboxCard.content else {
            return nil
        }
        if let convertedTaskCardID = inbox.convertedTaskCardID,
           let existing = cardMatching(
            sectionID: DashboardHomeDefaults.tasksSectionID,
            cardID: convertedTaskCardID
           ) {
            return existing
        }
        guard document?.sections.contains(where: { $0.id == DashboardHomeDefaults.tasksSectionID }) == true else {
            errorMessage = String(localized: "Dashboard task section is missing.")
            return nil
        }

        let now = clock()
        let taskCardID = idGenerator()
        let task = task(from: inbox, sourceLinks: inboxCard.sourceLinks)
        guard let canvas = createTaskCanvas(
            for: task,
            cardID: taskCardID,
            sourceLinks: inboxCard.sourceLinks,
            relatedRefs: inbox.relatedRefs
        ) else {
            return nil
        }

        var linkedTask = task
        linkedTask.canvasID = canvas.id
        let convertedTask = DashboardCard(
            id: taskCardID,
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .human,
                summary: "Converted from Start My Day inbox card \(inboxCard.id)."
            ),
            sourceLinks: inboxCard.sourceLinks,
            widgetRefs: inboxCard.widgetRefs,
            content: .task(linkedTask)
        )

        guard record(
            store: store,
            payload: .upsertCard(sectionID: DashboardHomeDefaults.tasksSectionID, card: convertedTask)
        ) else {
            if let projectRoot {
                canvasStoreFactory(projectRoot).deleteCanvas(canvasId: canvas.id)
            }
            return nil
        }

        inbox.state = .convertedToTask
        inbox.convertedTaskCardID = taskCardID
        inboxCard.content = .inbox(inbox)
        inboxCard.updatedAt = now
        guard record(store: store, payload: .upsertCard(sectionID: sectionID, card: inboxCard)) else {
            return nil
        }
        return cardMatching(sectionID: DashboardHomeDefaults.tasksSectionID, cardID: taskCardID)
    }

    @discardableResult
    func updateInboxState(sectionID: String, cardID: String, state: DashboardInboxState) -> Bool {
        updateInboxCard(sectionID: sectionID, cardID: cardID) { inbox, now in
            inbox.state = state
            if state == .dismissed {
                inbox.dismissedAt = now
                inbox.snoozedUntil = nil
            } else if state != .snoozed {
                inbox.snoozedUntil = nil
                if state == .new {
                    inbox.dismissedAt = nil
                }
            }
        }
    }

    func confidenceValidationError(_ raw: String) -> String? {
        guard let value = parsedConfidence(raw) else {
            return raw.trimmedForDashboard.isEmpty ? nil : "Inbox confidence must be between 0 and 1."
        }
        return (0...1).contains(value) ? nil : "Inbox confidence must be between 0 and 1."
    }

    func parsedConfidence(_ raw: String) -> Double? {
        let trimmed = raw.trimmedForDashboard
        guard !trimmed.isEmpty else { return nil }
        return Double(trimmed)
    }

    private func updateInboxCard(
        sectionID: String,
        cardID: String,
        mutate: (inout InboxCard, Date) -> Void
    ) -> Bool {
        guard let store, var card = cardMatching(sectionID: sectionID, cardID: cardID) else { return false }
        guard case .inbox(var inbox) = card.content else { return false }
        let now = clock()
        mutate(&inbox, now)
        card.content = .inbox(inbox)
        card.updatedAt = now
        return record(store: store, payload: .upsertCard(sectionID: sectionID, card: card))
    }

    private func task(from inbox: InboxCard, sourceLinks: [DashboardExternalRef]) -> TaskCard {
        TaskCard(
            title: inbox.suggestedAction?.nilIfBlankForDashboard ?? inbox.summary,
            summary: taskSummary(from: inbox),
            status: .todo,
            priority: inbox.priority,
            githubRefs: sourceLinks.refs(ofKind: .github),
            slackRefs: sourceLinks.refs(ofKind: .slack)
        )
    }

    private func taskSummary(from inbox: InboxCard) -> String {
        var lines = [inbox.summary]
        if let why = inbox.whyItMatters?.nilIfBlankForDashboard {
            lines.append("Why it matters: \(why)")
        }
        if let confidence = inbox.confidence {
            lines.append("Confidence: \(Int((confidence * 100).rounded()))%")
        }
        return lines.joined(separator: "\n\n")
    }
}
