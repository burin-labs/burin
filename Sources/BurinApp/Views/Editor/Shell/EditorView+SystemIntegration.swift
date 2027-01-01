//
//  EditorView+SystemIntegration.swift
//  BurinApp
//
//  Routes macOS system surfaces into the active editor window.
//

import Foundation

extension EditorView {
    func observeProjectBinding(_ workspace: Workspace?) {
        let root = workspace?.primary.path
        if workspace == nil || root != configuredConversationRoot || conversation.openingWorkspace != nil {
            conversation.openingWorkspace = workspace
        }
        if let pending = conversation.pendingSystemIntegrationAction, !pending.belongs(to: root) {
            conversation.pendingSystemIntegrationAction = nil
            conversation.deferredProjectPromptID = nil
        }
    }

    func finishProjectBinding(_ workspace: Workspace?) {
        guard let workspace,
              fileSystem.workspace?.primary.path == workspace.primary.path,
              conversation.projectRoot == workspace.primary.path,
              ChatHistoryService.shared.projectRoot == workspace.primary.path else { return }
        conversation.openingWorkspace = nil
    }

    func startTakingCommands() {
        fileSystem.mayLeaveProject = { [weak services = self.services] in services?.mayLeaveProject() ?? true }
        ProjectWindows.shared.runWaitingCommand()
    }

    func registerSystemIntegrationHandler() {
        SystemIntegrationActionHandler.shared.register(for: conversation) { action in
            handleSystemIntegrationAction(action)
        }
    }

    private func handleSystemIntegrationAction(_ action: SystemIntegrationAction) {
        if conversation.pendingSystemIntegrationAction?.preservesFirstPrompt(
            against: action, generation: conversation.executionGeneration
        ) == true || conversation.preservesReadyProjectPrompt(against: action) {
            showPendingProjectPromptNotice()
            return
        }
        if let projectPath = action.requestedProjectPath,
           !projectPath.isEmpty,
           !isProjectReady(projectPath) {
            conversation.pendingSystemIntegrationAction = PendingSystemIntegrationAction(
                action: action, generation: conversation.executionGeneration
            )
            if case .runAgentTask = action {
                conversation.reserveProjectPrompt()
            }
            if !isCurrentProject(projectPath) {
                fileSystem.openFolder(at: projectPath)
            }
            return
        }

        performSystemIntegrationAction(action)
    }

    func drainPendingSystemIntegrationAction() {
        guard let pending = conversation.pendingSystemIntegrationAction else { return }
        guard pending.isCurrent(generation: conversation.executionGeneration) else {
            conversation.pendingSystemIntegrationAction = nil
            conversation.deferredProjectPromptID = nil
            return
        }
        if let projectPath = pending.action.requestedProjectPath,
           !projectPath.isEmpty,
           !isProjectReady(projectPath) {
            return
        }
        conversation.pendingSystemIntegrationAction = nil
        performSystemIntegrationAction(pending.action)
    }

    private func performSystemIntegrationAction(_ action: SystemIntegrationAction) {
        switch action {
        case .openProject(let path):
            fileSystem.openFolder(at: path)

        case .openFile(let path, let projectPath):
            if !isCurrentProject(projectPath) {
                conversation.pendingSystemIntegrationAction = PendingSystemIntegrationAction(
                    action: action, generation: conversation.executionGeneration
                )
                fileSystem.openFolder(at: projectPath)
                return
            }
            let normalizedPath = (path as NSString).standardizingPath
            openFile(at: normalizedPath)
            selectedFilePath = normalizedPath
            isHomeTabActive = false
            fileSystem.revealFile(path: normalizedPath)

        case .runAgentTask(let prompt, _, let access):
            performAgentTask(prompt: prompt, access: access)

        case .openConversation(let id, _):
            guard ChatHistoryService.shared.conversation(id: id) != nil else {
                NotificationManager.shared.addNotification(
                    .error("Conversation not found", detail: id.uuidString)
                )
                return
            }
            showLLMPanel = true
            layoutPreference.showLLMPanel = true
            DispatcherConversationController.restore(
                conversation: conversation,
                chatHistory: ChatHistoryService.shared,
                id: id
            )
            NotificationCenter.default.post(name: .focusAIChatInput, object: nil)

        case .openCanonicalSession(let sessionID, let projectPath):
            openCanonicalSession(sessionID, projectPath: action.requestedProjectPath ?? projectPath)

        case .startDemo:
            Task { @MainActor in
                do {
                    let projectURL = try await Task.detached(priority: .userInitiated) {
                        try FirstRunDemoProject.prepare()
                    }.value
                    let request = FirstRunDemoProject.launchRequest(
                        projectURL: projectURL,
                        useOfflineMock: true
                    )
                    runFirstRunDemo(request)
                } catch {
                    NotificationManager.shared.addNotification(
                        .error("Could not start Burin demo", detail: error.localizedDescription)
                    )
                }
            }
        }
    }

    private func performAgentTask(prompt: String, access: AssistantAccess) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let workspace = conversation.openingWorkspace {
            handleSystemIntegrationAction(
                .runAgentTask(prompt: prompt, projectPath: workspace.primary.path, access: access)
            )
            return
        }
        let reservation = conversation.reserveProjectPrompt()
        guard conversation.prepareProjectPromptDelivery(prompt, reservation: reservation) else {
            showPendingProjectPromptNotice()
            return
        }
        showLLMPanel = true
        layoutPreference.showLLMPanel = true
        conversation.setAssistantAccess(access)
        if ChatHistoryService.shared.activeConversationId == nil {
            ChatHistoryService.shared.createConversation()
        }
        NotificationCenter.default.post(
            name: .focusAIChatInput,
            object: conversation,
            userInfo: [AssistiveCommandUserInfoKey.queuedProjectPromptID: reservation]
        )
    }

    private func showPendingProjectPromptNotice() {
        NotificationManager.shared.addNotification(
            .info("A task is waiting to start", detail: "The first request has been kept. Try the other request after it starts.")
        )
    }

    private func isCurrentProject(_ path: String) -> Bool {
        guard let rootPath = fileSystem.rootPath else { return false }
        return (rootPath as NSString).standardizingPath == (path as NSString).standardizingPath
    }

    private func isProjectReady(_ path: String) -> Bool {
        isCurrentProject(path)
            && conversation.openingWorkspace == nil
            && conversation.projectRoot == path
            && ChatHistoryService.shared.projectRoot == path
    }

    private func openCanonicalSession(_ sessionID: String, projectPath: String) {
        Task { @MainActor in
            let history = ChatHistoryService.shared
            if history.projectRoot != projectPath {
                await history.configure(projectRoot: projectPath)
            }
            guard isCurrentProject(projectPath), history.projectRoot == projectPath else { return }
            if BackgroundCompletionNotificationRoute.conversationID(
                for: sessionID,
                projectRoot: projectPath,
                in: history.conversations
            ) == nil {
                await history.loadConversations()
            }
            guard isCurrentProject(projectPath), history.projectRoot == projectPath else { return }
            guard let conversationID = BackgroundCompletionNotificationRoute.conversationID(
                for: sessionID,
                projectRoot: projectPath,
                in: history.conversations
            ) else {
                NotificationManager.shared.addNotification(
                    .error("Could not open agent run", detail: "Its recorded conversation is unavailable.")
                )
                return
            }
            performSystemIntegrationAction(
                .openConversation(id: conversationID, projectPath: projectPath)
            )
        }
    }
}
