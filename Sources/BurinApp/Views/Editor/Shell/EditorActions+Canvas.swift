// EditorActions+Canvas.swift
// burin
//
// Canvas open/create actions for EditorView.
//

import SwiftUI
import BurinServices
import CanvasCore
import CollaborationEngine
import BurinCore

extension EditorView {

    func openOrCreateCanvas(from path: String?, createIfMissing: Bool) {
        guard let root = fileSystem.rootPath else { return }
        let store = getOrCreateCanvasStore(projectRoot: root)
        let relativePath = relativeCanvasPath(from: path, root: root)

        if let doc = findExistingCanvas(for: relativePath ?? path, store: store) {
            activateCanvas(doc, store: store)
            return
        }

        if createIfMissing {
            let name = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Canvas"
            let doc = store.createCanvas(name: name, associatedPath: relativePath)
            activateCanvas(doc, store: store)
        }
    }

    func activateCanvas(_ doc: CanvasDocumentData, store: CanvasStore) {
        if let existing = openCanvases.first(where: { $0.canvasId == doc.id }) {
            selectedFilePath = nil
            activeMultibufferId = nil
            isHomeTabActive = false
            activeCanvasId = existing.canvasId
            updateActiveCanvasContext(document: existing.document)
            saveWorkspaceState()
            return
        }
        let vm = CanvasViewModel(document: doc, store: store)
        openCanvases.append(vm)
        selectedFilePath = nil
        activeMultibufferId = nil
        isHomeTabActive = false
        activeCanvasId = vm.canvasId
        updateActiveCanvasContext(document: vm.document)
        saveWorkspaceState()
    }

    func askAgent(from comment: CanvasComment, on canvas: CanvasViewModel) {
        guard let root = fileSystem.rootPath else {
            NotificationManager.shared.addNotification(.error("Open a project before asking the agent from a canvas comment"))
            return
        }
        dashboardHomeViewModel.configure(projectRoot: root)

        let chatHistory = conversation.chatHistory
        let existingThreadId = comment.threadId.flatMap { UUID(uuidString: $0) }
        let hasExistingThread = existingThreadId.flatMap { chatHistory.conversation(id: $0) } != nil
        let conversationId: UUID

        if let existingThreadId, hasExistingThread {
            DispatcherConversationController.restore(
                conversation: conversation,
                chatHistory: chatHistory,
                id: existingThreadId
            )
            conversationId = existingThreadId
        } else {
            let title = canvasCommentConversationTitle(comment: comment, canvas: canvas)
            DispatcherConversationController.createNew(
                conversation: conversation,
                chatHistory: chatHistory,
                title: title
            )
            conversationId = chatHistory.activeConversationId ?? chatHistory.createConversation(title: title)
            canvas.setCommentThreadId(comment.id, threadId: conversationId.uuidString)
        }

        if dashboardHomeViewModel.taskCard(forCanvasID: canvas.canvasId) != nil {
            _ = dashboardHomeViewModel.associateTaskConversation(
                canvasID: canvas.canvasId,
                conversationID: conversationId.uuidString
            )
        }

        let latestComment = canvas.document.comments[comment.id] ?? comment
        updateActiveCanvasContext(document: canvas.document, comment: latestComment)
        showLLMPanel = true
        layoutPreference.showLLMPanel = true
        saveWorkspaceState()

        if !hasExistingThread {
            conversation.sendMessage(
                canvasCommentLaunchPrompt(comment: latestComment, canvas: canvas),
                displayText: "Canvas comment, \(canvas.title)"
            )
        }
    }

    func openTaskCanvas(sectionID: String, cardID: String) {
        guard let root = fileSystem.rootPath else { return }
        guard let doc = dashboardHomeViewModel.ensureTaskCanvas(sectionID: sectionID, cardID: cardID) else {
            NotificationManager.shared.addNotification(.error("Could not open task canvas"))
            return
        }
        let store = getOrCreateCanvasStore(projectRoot: root)
        if let current = store.load(canvasId: doc.id) {
            activateCanvas(current, store: store)
        } else {
            activateCanvas(doc, store: store)
        }
    }

    func getOrCreateCanvasStore(projectRoot: String) -> CanvasStore {
        if let existing = canvasStore { return existing }
        let store = CanvasStore(projectRoot: projectRoot, siteId: SiteID.generate())
        canvasStore = store
        return store
    }

    func restoreCanvasState(from state: WorkspaceState, canSelect: Bool) {
        guard let root = fileSystem.rootPath,
              let ids = state.openCanvasIds, !ids.isEmpty else { return }
        let store = getOrCreateCanvasStore(projectRoot: root)
        for cid in ids {
            if let doc = store.load(canvasId: cid) {
                openCanvases.append(CanvasViewModel(document: doc, store: store))
            }
        }
        if canSelect, let aid = state.activeCanvasId, openCanvases.contains(where: { $0.canvasId == aid }) {
            activeCanvasId = aid
            selectedFilePath = nil
            isHomeTabActive = false
        }
    }

    private func relativeCanvasPath(from path: String?, root: String) -> String? {
        guard let p = path else { return nil }
        return p.hasPrefix(root) ? String(p.dropFirst(root.count + 1)) : p
    }

    private func findExistingCanvas(for path: String?, store: CanvasStore) -> CanvasDocumentData? {
        guard let path else { return nil }
        return store.canvasForPath(path)
    }

    private func updateActiveCanvasContext(document: CanvasDocumentData, comment: CanvasComment? = nil) {
        if let root = fileSystem.rootPath {
            dashboardHomeViewModel.configure(projectRoot: root)
        }
        let task = dashboardHomeViewModel.taskCard(forCanvasID: document.id)
        conversation.activeCanvasContext = CanvasAgentContext(
            canvasId: document.id,
            canvasName: document.name,
            associatedPath: document.associatedPath,
            commentId: comment?.id,
            commentBody: comment?.body,
            commentState: comment?.state.rawValue,
            commentThreadId: comment?.threadId,
            anchorX: comment?.anchor.x,
            anchorY: comment?.anchor.y,
            attachedElementIds: comment?.anchor.elementIds ?? [],
            taskCardId: task?.card.id,
            taskTitle: task?.task.title,
            taskSummary: task?.task.summary
        )
    }

    private func canvasCommentConversationTitle(comment: CanvasComment, canvas: CanvasViewModel) -> String {
        let trimmed = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.isEmpty ? canvas.title : String(trimmed.prefix(40))
        return "Canvas comment: \(prefix)"
    }

    private func canvasCommentLaunchPrompt(comment: CanvasComment, canvas: CanvasViewModel) -> String {
        let task = dashboardHomeViewModel.taskCard(forCanvasID: canvas.canvasId)
        var lines = [
            "A canvas comment requested an agent handoff.",
            "",
            "Canvas: \(canvas.title)",
            "Canvas ID: \(canvas.canvasId)"
        ]
        if let associatedPath = canvas.associatedPath {
            lines.append("Canvas path: \(associatedPath)")
        }
        if let task {
            lines.append("Task card ID: \(task.card.id)")
            lines.append("Task: \(task.task.title)")
            if let summary = task.task.summary {
                lines.append("Task summary: \(summary)")
            }
        }
        lines.append("Comment ID: \(comment.id)")
        lines.append("Comment point: x=\(comment.anchor.x), y=\(comment.anchor.y)")
        if !comment.anchor.elementIds.isEmpty {
            lines.append("Attached canvas elements: \(comment.anchor.elementIds.joined(separator: ", "))")
        }
        lines.append("")
        lines.append("Comment:")
        lines.append(comment.body)
        lines.append("")
        lines.append("Treat this conversation as scoped to that canvas comment. Answer the request and refer back to the comment ID if you need to update or resolve follow-up work.")
        return lines.joined(separator: "\n")
    }
}
