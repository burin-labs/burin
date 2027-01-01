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
            Task { await configureConversation() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .applyCodeCreateNewFile)) { notification in
            guard let code = notification.userInfo?["code"] as? String else { return }
            let language = notification.userInfo?["language"] as? String ?? ""
            createNewFileWithContent(code, language: language)
        }
        .onReceive(NotificationCenter.default.publisher(for: .restartCurrentLSP)) { _ in
            handleRestartCurrentLSP()
        }
        .onReceive(NotificationCenter.default.publisher(for: .restartAllLSP)) { _ in
            lspManager.restartAll()
            NotificationManager.shared.addNotification(
                .success("Restarting all language servers")
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .showLSPStatus)) { _ in
            handleShowLSPStatus()
        }
    }

    private var bodyWithNavigationNotifications: some View {
        bodyWithKeyboardShortcuts
        .onReceive(NotificationCenter.default.publisher(for: .gitCommit)) { _ in
            showGitCommit = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleDiffView)) { _ in
            if selectedFilePath != nil {
                showDiffView.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateBack)) { _ in
            navigateBack()
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateForward)) { _ in
            navigateForward()
        }
        .onReceive(NotificationCenter.default.publisher(for: .nextTab)) { _ in
            switchToAdjacentTab(offset: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .previousTab)) { _ in
            switchToAdjacentTab(offset: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gitPush)) { _ in
            handleGitPush()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gitPull)) { _ in
            handleGitPull()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openHomeDashboard)) { _ in
            openHomeDashboard()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openWorkflowNotification)) { _ in
            openSidebar(.inbox)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openTrustRecords)) { _ in
            openSidebar(.trust)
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
            EditorStateProvider.shared.cursorColumn = column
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
                NotificationCenter.default.post(name: .focusAIChatInput, object: nil)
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
        .onReceive(NotificationCenter.default.publisher(for: .reviewBranch)) { _ in
            codeReviewService.startReview(gitService: gitService)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pairReview)) { _ in
            pairReviewService.startReview(gitService: gitService)
        }
    }

    private var withAICommandHandlers: some View {
        withReviewHandlers
        .onReceive(NotificationCenter.default.publisher(for: .loadSkillFromPalette)) { _ in
            guard fileSystem.rootPath != nil else {
                NotificationManager.shared.addNotification(
                    .error("Open a project before loading a skill")
                )
                return
            }
            showLoadSkillPicker = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .addHook)) { _ in
            handleAddHookSelection()
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAIChat)) { _ in
            showLLMPanel = true
            NotificationCenter.default.post(name: .focusAIChatInput, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sendSelectionToAI)) { _ in
            NotificationCenter.default.post(name: .getEditorSelection, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .runLastBuildCommand)) { _ in
            if fileSystem.rootPath != nil, canLaunchProjectCommand() {
                conversation.sendMessage("Run the build command for this project and report any errors.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorSelectionResult)) { notification in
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
        .onReceive(NotificationCenter.default.publisher(for: .debugNavigateToLine)) { notification in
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
        .onReceive(NotificationCenter.default.publisher(for: .startDebugging)) { _ in
            showDebugLaunch = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleDebugSidebar)) { _ in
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
        .onReceive(NotificationCenter.default.publisher(for: .openWorkflowNotification)) { _ in
            openWorkflowInboxFromAgentMode()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openTrustRecords)) { _ in
            disableAgentMode()
            openSidebar(.trust)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFileInEditor), perform: handleAgentModeOpenFile)
    }

    private var agentModePresentationContent: some View {
        agentModeNavigationContent
        .preferredColorScheme(themeManager.activeScheme.swiftUIColorScheme)
        .onReceive(NotificationCenter.default.publisher(for: .openFolder)) { _ in
            fileSystem.openFolderDialog()
        }
        .onReceive(NotificationCenter.default.publisher(for: .newProject)) { _ in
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
            Task { await handleWorkspaceChange(from: oldWorkspace, to: newWorkspace) }
        }
        .onChange(of: fileSystem.workspaceTrustLevel) { _, _ in
            Task { await handleWorkspaceChange(from: fileSystem.workspace, to: fileSystem.workspace) }
        }
        .onChange(in: secrets, of: \.anthropicAPIKey) { _ in Task { await configureConversation() } }
        .onChange(in: modelRegistry, of: \.selectedModelId) { _ in Task { await configureConversation() } }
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
            await configureConversation()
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
        let fileSystemChange = fileSystem.reanchorWorkspace(to: path)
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
        case .alreadyPrimary:
            NotificationManager.shared.addNotification(.info("That folder is already the primary root", detail: name))
        case .missingWorkspace:
            NotificationManager.shared.addNotification(.error("Open a project before re-anchoring"))
        case .invalidPath:
            NotificationManager.shared.addNotification(.error("Choose a valid folder before re-anchoring"))
        }
    }
}
