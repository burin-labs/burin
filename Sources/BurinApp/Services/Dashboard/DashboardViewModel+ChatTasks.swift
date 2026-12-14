//
//  DashboardViewModel+ChatTasks.swift
//  burin
//

import Foundation
import BurinCore

@MainActor
extension DashboardViewModel {
    @discardableResult
    func createTaskFromChat(_ request: DashboardChatTaskRequest) -> DashboardCard? {
        let title = request.title.trimmedForDashboard
        guard !title.isEmpty else {
            errorMessage = String(localized: "Task title is required.")
            return nil
        }
        guard let store, let document else { return nil }

        if let conversationID = request.conversationID?.nilIfBlankForDashboard,
           let existing = taskCard(conversationID: conversationID) {
            return updateConversationTask(existing, with: request)
        }

        let sectionID = DashboardHomeDefaults.tasksSectionID
        guard document.sections.contains(where: { $0.id == sectionID }) else {
            errorMessage = String(localized: "Dashboard task section is missing.")
            return nil
        }

        let now = clock()
        let cardID = idGenerator()
        var task = TaskCard(
            title: title,
            summary: request.summary?.nilIfBlankForDashboard,
            status: .todo,
            priority: .normal,
            conversationID: request.conversationID?.nilIfBlankForDashboard,
            workflowID: request.workflowID?.nilIfBlankForDashboard,
            runIDs: request.runIDs.nonBlankDashboardValues.deduplicatedDashboardValues,
            githubRefs: request.githubRefs,
            slackRefs: request.slackRefs,
            widgetRefs: request.widgetRefs
        )
        guard let canvas = createTaskCanvas(for: task, cardID: cardID) else { return nil }
        task.canvasID = canvas.id

        let card = DashboardCard(
            id: cardID,
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .human,
                summary: "Created from chat"
            ),
            content: .task(task)
        )
        guard record(store: store, payload: .upsertCard(sectionID: sectionID, card: card)) else {
            if let projectRoot {
                canvasStoreFactory(projectRoot).deleteCanvas(canvasId: canvas.id)
            }
            return nil
        }
        return cardMatching(sectionID: sectionID, cardID: card.id)
    }

    private func updateConversationTask(
        _ existing: (sectionID: String, card: DashboardCard),
        with request: DashboardChatTaskRequest
    ) -> DashboardCard? {
        guard var card = cardMatching(sectionID: existing.sectionID, cardID: existing.card.id),
              case .task(var task) = card.content,
              let store else {
            return nil
        }

        task.summary = task.summary?.nilIfBlankForDashboard ?? request.summary?.nilIfBlankForDashboard
        task.workflowID = task.workflowID?.nilIfBlankForDashboard ?? request.workflowID?.nilIfBlankForDashboard
        task.runIDs = (task.runIDs + request.runIDs.nonBlankDashboardValues)
            .deduplicatedDashboardValues
        task.githubRefs = (task.githubRefs + request.githubRefs).deduplicatedDashboardRefs
        task.slackRefs = (task.slackRefs + request.slackRefs).deduplicatedDashboardRefs
        task.widgetRefs = (task.widgetRefs + request.widgetRefs).deduplicatedDashboardWidgetRefs

        var createdCanvasID: String?
        let canvasStore = projectRoot.map(canvasStoreFactory)
        if task.canvasID.flatMap({ canvasStore?.load(canvasId: $0) }) == nil {
            guard let canvas = createTaskCanvas(for: task, cardID: card.id) else { return nil }
            task.canvasID = canvas.id
            createdCanvasID = canvas.id
        }

        card.content = .task(task)
        card.updatedAt = clock()

        guard record(store: store, payload: .upsertCard(sectionID: existing.sectionID, card: card)) else {
            if let createdCanvasID, let canvasStore {
                canvasStore.deleteCanvas(canvasId: createdCanvasID)
            }
            return nil
        }
        return cardMatching(sectionID: existing.sectionID, cardID: card.id)
    }

    private func taskCard(conversationID: String) -> (sectionID: String, card: DashboardCard)? {
        guard let document else { return nil }
        for section in document.sections {
            if let card = section.cards.first(where: { card in
                guard case .task(let task) = card.content else { return false }
                return task.conversationID == conversationID
            }) {
                return (section.id, card)
            }
        }
        return nil
    }
}
