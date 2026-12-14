// EditorActions+Home.swift
// burin
//
// Burin Home open/close actions for EditorView.
//

import SwiftUI
import BurinCore

extension EditorView {
    func openHomeDashboard() {
        guard let root = fileSystem.rootPath else {
            NotificationManager.shared.addNotification(.error("Open a project before opening Burin Home"))
            return
        }
        dashboardHomeViewModel.configure(projectRoot: root)
        isHomeTabOpen = true
        activateHomeDashboard()
    }

    func activateHomeDashboard() {
        selectedFilePath = nil
        activeMultibufferId = nil
        activeCanvasId = nil
        isHomeTabActive = true
        saveWorkspaceState()
    }

    func closeHomeDashboard() {
        isHomeTabOpen = false
        if isHomeTabActive {
            isHomeTabActive = false
            if let path = openTabPaths.last {
                selectedFilePath = path
            } else if let document = openMultibuffers.last {
                activeMultibufferId = document.id
            } else if let canvas = openCanvases.last {
                activeCanvasId = canvas.canvasId
            }
        }
        saveWorkspaceState()
    }

    func deactivateHomeDashboard() {
        isHomeTabActive = false
    }

    func createHomeTaskFromChat(_ request: DashboardChatTaskRequest) {
        guard let root = fileSystem.rootPath else {
            NotificationManager.shared.addNotification(.error("Open a project before creating a Home task"))
            return
        }
        dashboardHomeViewModel.configure(projectRoot: root)
        guard let card = dashboardHomeViewModel.createTaskFromChat(request) else {
            let detail = dashboardHomeViewModel.errorMessage
            NotificationManager.shared.addNotification(.error("Could not create Home task", detail: detail))
            return
        }
        isHomeTabOpen = true
        activateHomeDashboard()
        NotificationManager.shared.addNotification(.success("Created Home task", detail: card.taskTitle))
    }
}

private extension DashboardCard {
    var taskTitle: String? {
        guard case .task(let task) = content else { return nil }
        return task.title
    }
}
