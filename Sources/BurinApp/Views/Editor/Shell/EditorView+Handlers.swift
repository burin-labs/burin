//
//  EditorView+Handlers.swift
//  burin
//
//  Notification handlers and AI-related view modifiers for EditorView.
//

import SwiftUI
import LSPClient
import BurinCore
import os

private let contentViewHandlerLogger = Logger(subsystem: "com.burin.code", category: "ContentViewHandlers")

extension EditorView {
    func handleSelectedFileSelectionChange(from oldPath: String?, to newPath: String?) {
        guard oldPath != newPath else { return }

        if suppressSelectionHistoryTracking {
            suppressSelectionHistoryTracking = false
        } else {
            if navigationHistory.currentLocation?.filePath != newPath {
                if let oldPath, navigationHistory.currentLocation?.filePath != oldPath {
                    navigationHistory.push(NavigationLocation(filePath: oldPath, line: caret.line))
                }
                if let newPath {
                    navigationHistory.push(NavigationLocation(filePath: newPath, line: nil))
                }
            }
        }

        caret.show(scope: nil)

        if let newPath {
            deactivateHomeDashboard()
            fileSystem.revealFile(path: newPath)
        }
    }

    /// Two properties, because one chain this long is too slow for Swift 6.3 to type-check.
    var bodyWithNotifications: some View {
        bodyWithNavigationNotifications
        .onReceive(NotificationCenter.default.publisher(for: .editorCursorMoved)) { notification in
            handleCursorMoved(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorContentDidChange)) { notification in
            guard let edit = notification.userInfo, let path = edit["filePath"] as? String else { return }
            services.selection.outline.textChanged(
                in: path, editedLine: edit["line"] as? Int, lineDelta: edit["lineDelta"] as? Int
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorTextSettled)) { notification in
            guard let path = notification.userInfo?["filePath"] as? String else { return }
            services.selection.outline.textSettled(in: path)
        }
        .onReceive(services.selection.outline.scopeChanged) { showCaretScope() }
        .onReceive(NotificationCenter.default.publisher(for: .modelChanged)) { _ in
            configureConversation()
        }
        .onWindowCommand(.applyCodeCreateNewFile) { notification in
            guard let code = notification.userInfo?["code"] as? String else { return }
            let language = notification.userInfo?["language"] as? String ?? ""
            createNewFileWithContent(code, language: language)
        }
        .onWindowCommand(.restartCurrentLSP, when: selectedFilePath != nil) { _ in
            handleRestartCurrentLSP()
        }
        .onWindowCommand(.restartAllLSP) { _ in
            lspManager.restartAll()
            NotificationManager.shared.addNotification(
                .success("Restarting all language servers")
            )
        }
        .onWindowCommand(.showLSPStatus) { _ in
            handleShowLSPStatus()
        }
    }

    private var bodyWithNavigationNotifications: some View {
        bodyWithKeyboardShortcuts
        .onWindowCommand(.gitCommit, when: fileSystem.rootPath != nil) { _ in
            showGitCommit = true
        }
        .onWindowCommand(.toggleDiffView, when: selectedFilePath != nil) { _ in
            if selectedFilePath != nil {
                showDiffView.toggle()
            }
        }
        .onWindowCommand(.navigateBack) { _ in
            navigateBack()
        }
        .onWindowCommand(.navigateForward) { _ in
            navigateForward()
        }
        .onWindowCommand(.nextTab, when: !openTabPaths.isEmpty) { _ in
            switchToAdjacentTab(offset: 1)
        }
        .onWindowCommand(.previousTab, when: !openTabPaths.isEmpty) { _ in
            switchToAdjacentTab(offset: -1)
        }
        .onWindowCommand(.gitPush, when: fileSystem.rootPath != nil) { _ in
            handleGitPush()
        }
        .onWindowCommand(.gitPull, when: fileSystem.rootPath != nil) { _ in
            handleGitPull()
        }
        .onWindowCommand(.openHomeDashboard) { _ in
            openHomeDashboard()
        }
        .onWindowCommand(.openWorkflowNotification) { _ in
            openSidebar(.inbox)
        }
        .onWindowCommand(.openTrustRecords) { _ in
            openSidebar(.trust)
        }
        .onWindowCommand(.attachLocalAgentSessionToConversation) { notification in
            guard let request = LocalAgentConversationAttachRequest(notification: notification) else { return }
            showLLMPanel = true
            Task { await conversation.attachLocalAgentSession(request) }
        }
    }

    func handleCursorMoved(_ notification: Notification) {
        guard let line = notification.userInfo?["line"] as? Int,
              let column = notification.userInfo?["column"] as? Int else { return }
        // Another window may show the same file, with a caret of its own.
        if let source = notification.object as? NSWindow, source !== services.window { return }
        let file = (notification.userInfo?["filePath"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? selectedFilePath
        // An editor also tells where its caret is when it comes on screen. That
        // keeps the line saved for the file, and is not news from the other half
        // of a split.
        let hasMoved = notification.userInfo?["hasMoved"] as? Bool ?? true
        guard hasMoved || file == selectedFilePath else { return }
        let isOnNewLine = caret.line != line
        caret.move(toLine: line, column: column, in: hasMoved ? file : nil)
        if services.window?.isBehindAnotherProject != true {
            EditorStateProvider.shared.cursorLine = line
        }
        // The other half of a split can show another file.
        guard file == selectedFilePath else { return }
        services.selection.outline.moveCaret(toLine: line)
        if isOnNewLine { showCaretScope() }
    }

    /// Names the symbol and the MARK section around the caret in the breadcrumbs.
    func showCaretScope() {
        guard let path = selectedFilePath else { return caret.show(scope: nil) }
        guard let marks = caret.marksByPath[path] else {
            Task {
                caret.marksByPath[path] = await Self.readMarks(in: path)
                if selectedFilePath == path { showCaretScope() }
            }
            return
        }
        let mark = findContainingPragma(pragmas: marks, cursorLine: caret.line)
        let symbol = services.selection.outline.scope.map(scopeLabel)
        let names = [mark, symbol].compactMap { $0 }
        caret.show(scope: names.isEmpty ? nil : names.joined(separator: " > "))
    }

    @concurrent
    private nonisolated static func readMarks(in path: String) async -> [(line: Int, name: String)] {
        let content: String
        do {
            content = try String(contentsOfFile: path, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            contentViewHandlerLogger.error("Failed to read file for pragma extraction \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }
        return PragmaExtractor.extractAll(from: content, language: URL(fileURLWithPath: path).pathExtension.lowercased())
            .filter { $0.kind == .mark }
            .map { (line: $0.line, name: $0.name) }
    }

    func handleRestartCurrentLSP() {
        if let path = selectedFilePath {
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            lspManager.restartServer(forExtension: ext)
            NotificationManager.shared.addNotification(
                .success("Restarting LSP server for .\(ext) files")
            )
        }
    }

    func handleShowLSPStatus() {
        let statuses = lspManager.activeServers
        if statuses.isEmpty {
            NotificationManager.shared.addNotification(
                .info("No language servers running")
            )
        } else {
            let summary = statuses.map { "\($0.key): \($0.value ? "running" : "stopped")" }
                .sorted()
                .joined(separator: ", ")
            NotificationManager.shared.addNotification(
                .info("LSP Servers: \(summary)")
            )
        }
    }

    func handleLoadSkillSelection(_ skillName: String) {
        showLLMPanel = true
        Task {
            do {
                try await conversation.loadSkill(named: skillName)
                NotificationManager.shared.addNotification(
                    .success(
                        "Loaded skill \(skillName)",
                        detail: "It will apply on future turns in this conversation."
                    )
                )
                services.focusMessageBox()
            } catch {
                NotificationManager.shared.addNotification(
                    .error(
                        "Failed to load skill \(skillName)",
                        detail: error.localizedDescription
                    )
                )
            }
        }
    }

    var bodyWithAIHandlers: some View {
        withDebugCommandHandlers
    }

    private var withReviewHandlers: some View {
        bodyWithNotifications
        .onReceive(NotificationCenter.default.publisher(for: .commitDetected)) { _ in
            let branch = gitService.currentBranch
            if branch != "main" && branch != "master" && branch != "HEAD" && !branch.isEmpty {
                withAnimation(BurinMotion.standard) {
                    codeReviewService.showReviewBanner = true
                }
            }
        }
        .onWindowCommand(.reviewBranch, when: fileSystem.rootPath != nil) { _ in
            codeReviewService.startReview(gitService: gitService)
        }
        .onWindowCommand(.pairReview, when: fileSystem.rootPath != nil) { _ in
            pairReviewService.startReview(gitService: gitService)
        }
    }

    private var withAICommandHandlers: some View {
        withReviewHandlers
        .onWindowCommand(.loadSkillFromPalette, when: fileSystem.rootPath != nil) { _ in
            guard fileSystem.rootPath != nil else {
                NotificationManager.shared.addNotification(
                    .error("Open a project before loading a skill")
                )
                return
            }
            showLoadSkillPicker = true
        }
        .onWindowCommand(.addHook) { _ in
            handleAddHookSelection()
        }
        .onWindowCommand(.focusAIChat) { _ in
            showLLMPanel = true
            services.focusMessageBox()
        }
        .onWindowCommand(.startPlanMode) { _ in
            showLLMPanel = true
            services.focusMessageBox(start: "/plan ")
        }
        .onWindowCommand(.sendSelectionToAI, when: selectedFilePath != nil) { _ in
            NotificationCenter.default.post(name: .getEditorSelection, object: nil)
        }
        .onWindowCommand(.runLastBuildCommand, when: fileSystem.rootPath != nil) { _ in
            if fileSystem.rootPath != nil, canLaunchProjectCommand() {
                conversation.sendMessage(EditorServices.buildRequest)
            }
        }
        .onWindowCommand(.editorSelectionResult) { notification in
            if let selection = notification.userInfo?["selection"] as? String,
               let filePath = notification.userInfo?["filePath"] as? String {
                showLLMPanel = true
                conversation.sendMessage(
                    aiExplanationMessage(selection: selection, filePath: filePath),
                    displayText: "Explain, \(URL(fileURLWithPath: filePath).lastPathComponent)"
                )
            }
        }
    }

    private var withDebugCommandHandlers: some View {
        withDebugSheets(withAICommandHandlers)
        .onWindowCommand(.debugNavigateToLine) { notification in
            if let filePath = notification.userInfo?["filePath"] as? String,
               let line = notification.userInfo?["line"] as? Int {
                selectedFilePath = filePath
                NotificationCenter.default.post(
                    name: .editorScrollToLine,
                    object: nil,
                    userInfo: ["line": line]
                )
            }
        }
        .onWindowCommand(.startDebugging) { _ in
            showDebugLaunch = true
        }
        .onWindowCommand(.toggleDebugSidebar) { _ in
            paneSizes.toggle(.debugSidebar, &showDebugSidebar)
        }
        .onChange(of: debugManager.isDebugging) {
            if debugManager.isDebugging {
                showDebugSidebar = true
                bottomPanelTab = .output
                showTerminal = true
            }
        }
        .sheet(isPresented: $showDebugLaunch) {
            DebugLaunchView(
                debugManager: debugManager,
                projectRoot: fileSystem.rootPath ?? NSHomeDirectory(),
                isPresented: $showDebugLaunch
            )
        }
    }

    var agentModeContent: some View {
        agentModeLifecycleContent
    }

    private var agentModeRootContent: some View {
        AgentModeView(
            conversation: conversation,
            fileSystem: fileSystem,
            harnSidebarStore: harnSidebarStore,
            openWorkflowInbox: openWorkflowInboxFromAgentMode
        )
        .frame(
            minWidth: MainWindowFramePolicy.minimumContentSize.width,
            minHeight: MainWindowFramePolicy.minimumContentSize.height
        )
    }

    private var agentModeNavigationContent: some View {
        agentModeRootContent
        .onReceive(NotificationCenter.default.publisher(for: .toggleAgentMode)) { _ in
            syncAgentModeFromDefaults()
        }
        .onWindowCommand(.openWorkflowNotification) { _ in
            openWorkflowInboxFromAgentMode()
        }
        .onWindowCommand(.openTrustRecords) { _ in
            disableAgentMode()
            openSidebar(.trust)
        }
        .onWindowCommand(.openFileInEditor, perform: handleAgentModeOpenFile)
        .onWindowCommand(.focusAIChat) { _ in services.focusMessageBox() }
        .onWindowCommand(.startPlanMode) { _ in services.focusMessageBox(start: "/plan ") }
    }

    private var agentModePresentationContent: some View {
        agentModeNavigationContent
        .preferredColorScheme(themeManager.activeScheme.swiftUIColorScheme)
        .onWindowCommand(.openFolder) { _ in
            fileSystem.openFolderDialog()
        }
        .onWindowCommand(.openRecentProject) { notification in
            if let path = notification.userInfo?["path"] as? String { fileSystem.openFolder(at: path) }
        }
        .onWindowCommand(.newProject) { _ in
            showNewProjectWizard = true
        }
    }

    private var agentModeLifecycleContent: some View {
        agentModePresentationContent
        .onReceive(fileSystem.$workspace) { workspace in
            observeProjectBinding(workspace)
            submitAutomationPromptOnProjectOpen(workspace)
        }
        .onChange(of: fileSystem.workspace) { oldWorkspace, newWorkspace in
            Task { await handleWorkspaceChanged(oldWorkspace: oldWorkspace, newWorkspace: newWorkspace) }
        }
        .onChange(of: fileSystem.workspaceTrustLevel) { _, _ in
            Task { await handleWorkspaceTrustChanged() }
        }
        .onChange(in: secrets, of: \.anthropicAPIKey) { _ in configureConversation() }
        .onChange(in: modelRegistry, of: \.selectedModelId) { _ in configureConversation() }
        .task { await handleAgentModeAppear() }
    }

    private func syncAgentModeFromDefaults() {
        isAgentMode = SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled)
    }

    private func disableAgentMode() {
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
        isAgentMode = false
    }

    private func openWorkflowInboxFromAgentMode() {
        disableAgentMode()
        openSidebar(.inbox)
    }

    private func handleAgentModeOpenFile(_ notification: Notification) {
        guard let path = notification.userInfo?["filePath"] as? String else { return }
        disableAgentMode()
        openFile(at: path)
        show(path, askedBy: notification)
    }

    /// Agent-first mode is a branch of the editor hierarchy, so toggling it in
    /// Settings tears down one subtree and appears in the other — with the same
    /// project already configured. Re-running project configuration there
    /// re-walks the tree for run configurations and re-reads the project's
    /// manifests, which is what froze the window on the toggle. Configure only
    /// when the workspace actually differs from the one already configured,
    /// mirroring `handleWorkspaceChanged`'s early return (bc#6610).
    private func handleAgentModeAppear() async {
        let root = fileSystem.workspace?.primary.path
        if root != configuredConversationRoot {
            configuredConversationRoot = root
            configureConversation()
        }
        if let path = initialProjectPath, fileSystem.rootPath == nil {
            fileSystem.openFolder(at: path)
        }
        registerSystemIntegrationHandler()
    }

    private func aiExplanationMessage(selection: String, filePath: String) -> String {
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let intro = "Here is the selected code from " + fileName + ":"
        let codeBlock = """
        ```
        \(selection)
        ```
        """
        return [intro, codeBlock, "Explain this code."].joined(separator: "\n\n")
    }

    private func handleAddHookSelection() {
        guard fileSystem.rootPath != nil else {
            NotificationManager.shared.addNotification(.error("Open a project before adding a hook"))
            return
        }
        showAddHookSheet = true
    }

    func handleAddRootCommandSelection() {
        handleAddRootCommandSelection(scopeAlert: nil)
    }

    func handleReanchorCommandSelection() {
        handleReanchorCommandSelection(scopeAlert: nil)
    }

    /// A scope alert supplies its folder; the command asks for one. The shell
    /// owns one conversation's workspace, so an alert from any other panel is
    /// refused rather than applied to the wrong workspace.
    func handleAddRootCommandSelection(scopeAlert: ScopeAlertRequest?) {
        guard acceptsScopeAlert(scopeAlert) else { return }
        guard fileSystem.workspace != nil else {
            NotificationManager.shared.addNotification(.error("Open a project before adding a root"))
            return
        }
        guard let path = scopeAlert?.path ?? fileSystem.chooseAdditionalRootPath() else { return }
        pendingAddRootRequest = WorkspaceRootMountRequest(
            path: path,
            source: scopeAlert.map { .scopeAlert(reminderID: $0.reminderID) } ?? .command,
            mountMode: DefaultWorkspaceMountModeSettings.load()
        )
    }

    func handleReanchorCommandSelection(scopeAlert: ScopeAlertRequest?) {
        guard acceptsScopeAlert(scopeAlert) else { return }
        guard fileSystem.workspace != nil else {
            NotificationManager.shared.addNotification(.error("Open a project before re-anchoring"))
            return
        }
        guard let path = scopeAlert?.path ?? fileSystem.chooseReanchorWorkspacePath() else { return }
        pendingReanchorRequest = WorkspaceReanchorRequest(
            path: path,
            source: scopeAlert.map { .scopeAlert(reminderID: $0.reminderID) } ?? .command
        )
    }

    func presentCreateWorktreeFlow() {
        worktreeManagerStartsInCreateMode = true
        showWorktreeManager = true
    }

    func presentManageWorktrees() {
        worktreeManagerStartsInCreateMode = false
        showWorktreeManager = true
    }

    func confirmAddRootRequest(_ request: WorkspaceRootMountRequest, mode: MountMode) {
        let fileSystemChange = fileSystem.mountWorkspaceRoot(path: request.path, mountMode: mode)
        let conversationChange = conversation.mountWorkspaceRoot(path: request.path, mountMode: mode)
        pendingAddRootRequest = nil
        let change = fileSystemChange.didChange ? fileSystemChange : conversationChange
        if case .scopeAlert(let reminderID) = request.source, change.didChange || change == .alreadyMounted {
            ScopeAlertReminderContext.postResolved(reminderID: reminderID, for: conversation)
        }
        notifyWorkspaceRootMountResult(change, path: request.path)
    }

    func confirmReanchorRequest(
        _ request: WorkspaceReanchorRequest,
        carryConversation: Bool,
        compactTranscript: Bool
    ) {
        pendingReanchorRequest = nil
        let change = applyWorkspaceReanchor(
            path: request.path,
            carryConversation: carryConversation,
            compactTranscript: compactTranscript
        )
        if case .scopeAlert(let reminderID) = request.source, change.didChange || change == .alreadyPrimary {
            ScopeAlertReminderContext.postResolved(reminderID: reminderID, for: conversation)
        }
        notifyWorkspaceReanchorResult(change, path: request.path)
    }

    private func acceptsScopeAlert(_ scopeAlert: ScopeAlertRequest?) -> Bool {
        guard let origin = scopeAlert?.origin else { return true }
        return origin === conversation
    }

    func switchToWorktree(_ path: String) {
        let change = applyWorkspaceReanchor(
            path: path,
            carryConversation: true,
            compactTranscript: false
        )
        notifyWorkspaceReanchorResult(change, path: path)
    }

    func syncWorkspaceWorktreesFromGitService(_ infos: [WorktreeInfo]) {
        fileSystem.updateWorkspaceWorktrees(infos.map(Worktree.init))
    }

    private func applyWorkspaceReanchor(
        path: String,
        carryConversation: Bool,
        compactTranscript: Bool
    ) -> WorkspaceReanchorChange {
        let fileSystemChange = fileSystem.reanchorWorkspace(to: path, keepsReply: carryConversation)
        guard fileSystemChange != .cancelled else { return .cancelled }
        let conversationChange = conversation.reanchorWorkspace(
            path: path,
            carryConversation: carryConversation,
            compactTranscript: compactTranscript
        )
        if fileSystemChange.didChange || conversationChange.didChange {
            gitService.refresh(projectRoot: (path as NSString).standardizingPath)
        }
        return fileSystemChange.didChange ? fileSystemChange : conversationChange
    }

    func notifyWorkspaceRootMountResult(_ change: WorkspaceRootMountChange, path: String) {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        switch change {
        case .added:
            NotificationManager.shared.addNotification(.success("Added workspace root", detail: name))
        case .updated:
            NotificationManager.shared.addNotification(.success("Updated workspace root", detail: name))
        case .alreadyMounted:
            NotificationManager.shared.addNotification(.info("Root already mounted", detail: name))
        case .primaryRoot:
            NotificationManager.shared.addNotification(.info("That folder is already the primary root", detail: name))
        case .missingWorkspace:
            NotificationManager.shared.addNotification(.error("Open a project before adding a root"))
        case .invalidPath:
            NotificationManager.shared.addNotification(.error("Choose a valid folder before adding a root"))
        }
    }

    func notifyWorkspaceReanchorResult(_ change: WorkspaceReanchorChange, path: String) {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        switch change {
        case .reanchored:
            NotificationManager.shared.addNotification(.success("Re-anchored workspace", detail: name))
        case .cancelled:
            break
        case .alreadyPrimary:
            NotificationManager.shared.addNotification(.info("That folder is already the primary root", detail: name))
        case .missingWorkspace:
            NotificationManager.shared.addNotification(.error("Open a project before re-anchoring"))
        case .invalidPath:
            NotificationManager.shared.addNotification(.error("Choose a valid folder before re-anchoring"))
        }
    }
}
