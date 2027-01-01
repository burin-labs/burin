// EditorView+ObserverHandlers.swift
// Workspace, file, command, and enrichment observer handlers.

import SwiftUI
import LSPClient
import BurinCore
import CanvasCore
import os

private let contentViewObserversLogger = Logger(subsystem: "com.burin.code", category: "ContentViewObservers")

extension EditorView {
    /// Configure everything a newly opened project needs.
    ///
    /// The scans this drives — the session-history query, run-configuration
    /// detection, the landing-file walk — all run off the main actor now, so
    /// the window stays live while they finish. `isOpeningProject` is what the
    /// user sees during the gap (bc#6610).
    func handleWorkspaceChanged(oldWorkspace: Workspace?, newWorkspace: Workspace?) async {
        let oldRoot = oldWorkspace?.primary.path
        let newRoot = newWorkspace?.primary.path
        if oldRoot == newRoot {
            if let newWorkspace {
                conversation.workspace = newWorkspace
                conversation.toolExecutor?.apply(workspace: newWorkspace)
                WorkspaceSelection.shared.configure(workspace: newWorkspace)
            }
            return
        }

        if let oldWorkspace {
            workspaceManager.save(state: currentWorkspaceState(), for: oldWorkspace)
            ChatHistoryService.shared.flushPendingSave()
        }

        if oldRoot != nil {
            resetEditorStateForWorkspaceSwitch()
        }

        isOpeningProject = newRoot != nil
        defer { isOpeningProject = false }

        await configureConversation()
        guard fileSystem.workspace?.primary.path == newRoot else { return }
        configuredConversationRoot = newRoot
        if let workspace = newWorkspace {
            await configureServices(for: workspace)
            seedPendingHandoffIfNeeded(for: workspace)
        }

        let shouldOpenTargetFileOnly = newRoot.map { root in
            conversation.pendingSystemIntegrationAction?.action.opensSpecificFile(inProject: root) == true
        } ?? false
        let restoredWorkspace = shouldOpenTargetFileOnly ? false : restoreWorkspaceState()
        applyAutomationBootstrapIfNeeded()
        if !shouldOpenTargetFileOnly && (!restoredWorkspace || (
            selectedFilePath == nil &&
            openTabPaths.isEmpty &&
            activeCanvasId == nil &&
            activeMultibufferId == nil &&
            !isHomeTabActive
        )) {
            await openInitialProjectLandingIfNeeded()
        }

        if CrashDetectionService.shared.previousSessionCrashed {
            let files = CrashDetectionService.shared.recoverableFiles()
            if !files.isEmpty {
                recoverableFiles = files
                showRecoveryPrompt = true
            }
        }

        finishProjectBinding(newWorkspace)
        drainPendingSystemIntegrationAction()
    }

    func handleWorktreeManagerDidChangeWorktrees() {
        fileSystem.refreshWorkspaceWorktrees()
        if let root = fileSystem.rootPath {
            gitService.refresh(projectRoot: root)
        }
    }

    func resetWorktreeManagerPresentationMode() {
        worktreeManagerStartsInCreateMode = false
    }

    func handleWorkspaceTrustChanged() async {
        guard let workspace = fileSystem.workspace else { return }
        conversation.stopIfTrustWasTakenAway()
        await configureConversation()
        await configureServices(for: workspace)
    }

    func resetEditorStateForWorkspaceSwitch() {
        for path in openTabPaths {
            openDocuments[path]?.stopWatching()
        }
        openDocuments = [:]
        openTabPaths = []
        pinnedTabPaths = []
        previewTabPath = nil
        selectedFilePath = nil
        openMultibuffers = []
        activeMultibufferId = nil
        openCanvases = []
        activeCanvasId = nil
        canvasStore = nil
        isHomeTabOpen = false
        isHomeTabActive = false
        dashboardHomeViewModel.configure(projectRoot: nil)
        isEnriching = false
        dismissEnrichmentPrompt()
        enrichmentEstimate = nil
        enrichmentReadinessStatus = .hidden
        enrichmentPhase = "Analyzing conventions..."
    }

    func configureServices(for workspace: Workspace) async {
        let root = workspace.primary.path
        let trustLevel = WorkspaceTrustStore.effectiveTrustLevel(projectRoot: root)
        gitService.refresh(projectRoot: root)
        projectState.configure(workspace: workspace)
        MCPConfigStore.shared.reloadShownServers(of: root)
        if trustLevel.allowsProjectCapabilities {
            WorktreeBootstrapService.dispatchFromMainProjectIfNeeded(projectRoot: root)
        }
        TestRunnerService.shared.detectTestRunner(projectRoot: root)
        UnsavedChangesManager.shared.projectRoot = root
        await ChatHistoryService.shared.configure(projectRoot: root)
        guard fileSystem.workspace?.primary.path == root,
              ChatHistoryService.shared.projectRoot == root else { return }
        if ChatHistoryService.shared.conversations.isEmpty {
            ChatHistoryService.shared.createConversation()
        }
        // Evaluate the preconditions a turn depends on while the user is still
        // orienting. The runtime check stages a copy of the package projection
        // and walks its content hashes, so paying for it here is what lets the
        // gate in front of the first turn answer immediately.
        let testbenchSettings = TestbenchRunSettingsStore.shared
        testbenchSettings.configure(projectRoot: root)
        let modelSource = testbenchSettings.settings.mode.modelSource
        Task {
            await BurinSessionReadiness.shared.refresh(
                projectRoot: root,
                modelSource: modelSource
            )
        }
        RepoScanner.shared.configure(projectRoot: root)
        RepoScanner.shared.scan()
        CoverageService.shared.configure(projectRoot: root)
        recentProjects.recordProject(path: root, name: workspace.primary.displayName)
        if secrets.hasGitHubToken {
            gitHubService.configure(token: secrets.githubToken)
            Task { await gitHubService.detectRepo(projectRoot: root) }
        }
        canvasStore = getOrCreateCanvasStore(projectRoot: root)
        ACPBridge.shared.configure(projectRoot: root)
        extensionRegistry.scan(projectRoot: root, workspaceTrust: trustLevel)
        for entry in extensionRegistry.contributions(ofKind: ContributionKind.theme) {
            guard let file = entry.contribution.config["file"]?.stringValue else { continue }
            let themePath = (entry.installed.basePath as NSString).appendingPathComponent(file)
            let themeId = "\(entry.installed.id).\(entry.contribution.id)"
            _ = themeManager.loadExtensionTheme(id: themeId, from: themePath)
        }
        // Non-intrusive recommender: surface project-recommended extensions
        // (from checked-in .burin/extensions.json, minus installed + unwanted).
        let recommended = extensionRegistry.recommendedNotInstalled(projectRoot: root)
        if !recommended.isEmpty {
            var names = recommended.prefix(3).joined(separator: ", ")
            if recommended.count > 3 { names += L10n.Extensions.recommendationOverflow }
            NotificationManager.shared.addNotification(
                .info(L10n.Extensions.projectRecommends(count: recommended.count, names: names)))
        }
    }

    func handleContentAppear() async {
        LocalAgentConversationAttachCoordinator.shared.register(conversation: conversation) {
            showLLMPanel = true
        }
        await configureConversation()
        configuredConversationRoot = fileSystem.workspace?.primary.path
        applyAutomationBootstrapIfNeeded()
        registerSystemIntegrationHandler()
    }

    func handleOpenTabPathsChanged(_: [String]) {
        saveWorkspaceState()
        UnsavedChangesManager.shared.openDocuments = openDocuments
        EditorStateProvider.shared.openTabPaths = openTabPaths
        EditorStateProvider.shared.unsavedPaths = Set(openDocuments.filter { $0.value.hasUnsavedChanges }.map { $0.key })
        publishAutomationSnapshot()
    }

    func handleWorkspaceChromeChanged(_: Bool) {
        saveWorkspaceState()
        publishAutomationSnapshot()
    }

    func handleExpandedDirectoriesChanged(_: Set<String>) {
        saveWorkspaceState()
    }

    var bodyWithFileHandlers: some View {
        bodyWithTabFileHandlers
    }

    var bodyWithWorkspaceFileHandlers: some View {
        bodyWithObservers
        .onReceive(NotificationCenter.default.publisher(for: .openFolder)) { _ in
            fileSystem.openFolderDialog()
        }
        .onReceive(NotificationCenter.default.publisher(for: .addRootToWorkspace)) { notification in
            handleAddRootCommandSelection(scopeAlert: ScopeAlertReminderContext.request(from: notification))
        }
        .onReceive(NotificationCenter.default.publisher(for: .reanchorWorkspace)) { notification in
            handleReanchorCommandSelection(scopeAlert: ScopeAlertReminderContext.request(from: notification))
        }
        .onReceive(NotificationCenter.default.publisher(for: .newProject)) { _ in
            showNewProjectWizard = true
        }
    }

    var bodyWithEditorNavigationHandlers: some View {
        bodyWithWorkspaceFileHandlers
        .onReceive(NotificationCenter.default.publisher(for: .openFileInEditor)) { notification in
            if let path = notification.userInfo?["filePath"] as? String {
                let resolved = resolveWorkspaceRelativePath(path)
                fileSystem.revealFile(path: resolved)
                selectedFilePath = resolved
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openPromptTemplateSpan)) { notification in
            // Transcript → template navigation (#95). Look up the span
            // via the unified provenance service, then open the file
            // and reveal the originating line. Graceful no-op when no
            // debug client is alive or the promptId is stale.
            guard
                let promptId = notification.userInfo?["promptId"] as? String,
                let offset = notification.userInfo?["outputOffset"] as? Int,
                let client = debugManager.client
            else { return }
            Task { @MainActor in
                do {
                    let span = try await client.promptProvenance(
                        promptId: promptId,
                        outputOffset: offset
                    )
                    let resolved = resolveWorkspaceRelativePath(span.templateUri)
                    fileSystem.revealFile(path: resolved)
                    selectedFilePath = resolved
                    // Let the document load before addressing its native editor.
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    let location: [AnyHashable: Any] = [
                        "filePath": resolved,
                        "line": span.templateLine,
                        "column": span.templateCol
                    ]
                    NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: location)
                    NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: location)
                } catch {
                    contentViewObserversLogger.warning(
                        "promptProvenance lookup failed: \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .revealDirectoryInTree)) { notification in
            if let path = notification.userInfo?["directoryPath"] as? String {
                let resolved = resolveWorkspaceRelativePath(path)
                fileSystem.revealDirectory(path: resolved)
                highlightedDirectoryPath = resolved
                // Auto-clear highlight after a few seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if highlightedDirectoryPath == resolved {
                        highlightedDirectoryPath = nil
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openRecentProject)) { notification in
            if let path = notification.userInfo?["path"] as? String {
                fileSystem.openFolder(at: path)
            }
        }
    }

    var bodyWithTabFileHandlers: some View {
        bodyWithEditorNavigationHandlers
        .onReceive(NotificationCenter.default.publisher(for: .closeTab)) { _ in
            if isHomeTabActive {
                closeHomeDashboard()
            } else if let path = selectedFilePath {
                closeTab(path: path)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newFile)) { _ in
            createNewUntitledFile()
        }
        .onReceive(NotificationCenter.default.publisher(for: .saveFile)) { _ in
            acceptPendingEditsAndSave()
            // Invalidate pragma cache for saved file so breadcrumbs pick up changes
            if let path = selectedFilePath {
                caret.marksByPath.removeValue(forKey: path)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .saveAllFiles)) { _ in
            saveAllOpenFiles()
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileTreeOpenPreview)) { notification in
            if let path = notification.userInfo?["path"] as? String {
                openFileAsPreview(at: path)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileTreeOpenPermanent)) { notification in
            if let path = notification.userInfo?["path"] as? String {
                openFile(at: path)
                selectedFilePath = path
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .previewTabPromote)) { notification in
            if let path = notification.userInfo?["filePath"] as? String,
               previewTabPath == path {
                promotePreviewTab()
            }
        }
    }

    func resolveWorkspaceRelativePath(_ path: String) -> String {
        guard !path.hasPrefix("/"), let rootPath = fileSystem.rootPath else { return path }
        return (rootPath as NSString).appendingPathComponent(path)
    }

    var bodyWithKeyboardShortcuts: some View {
        bodyWithPaletteCommandHandlers
    }

    var bodyWithAuxiliaryCommandObservers: some View {
        bodyWithEnrichmentPrompt
        .onReceive(NotificationCenter.default.publisher(for: .openProjectSearch)) { _ in
            showProjectSearch = true
        }
        .modifier(HumanHypothesisCaptureObserverModifier(
            projectRoot: fileSystem.rootPath,
            draft: $hypothesisCaptureDraft,
            isPresented: $showHypothesisCapture
        ))
        .modifier(AgentContextWorkbenchObserverModifier(
            projectRoot: fileSystem.rootPath,
            showAgentContextWorkbench: $showAgentContextWorkbench
        ))
        .onReceive(NotificationCenter.default.publisher(for: .openHarnNotebook)) { _ in
            guard FeatureFlags.shared.isNotificationVisible(.openHarnNotebook) else { return }
            openHarnNotebookFromCommand()
        }
        .modifier(ShowEngineVersionObserverModifier())
        .modifier(ReportProblemObserverModifier(conversation: conversation))
        .modifier(ImportPackObserverModifier(projectRoot: fileSystem.rootPath))
        .modifier(ComposeDayPlanObserverModifier(
            conversation: conversation,
            projectRoot: fileSystem.rootPath,
            roots: fileSystem.workspace?.allRootPaths ?? [],
            openLedgerItems: { [conversation] roots in conversation.dayPlanLedgerItems(roots: roots) }
        ))
    }

    var bodyWithPanelCommandObservers: some View {
        bodyWithAuxiliaryCommandObservers
        .onReceive(NotificationCenter.default.publisher(for: .toggleTerminal)) { _ in
            showTerminal.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTerminalTab)) { _ in
            openTerminalTab()
        }
        .onReceive(NotificationCenter.default.publisher(for: .analyzeProjectConventions)) { _ in
            reviewConventionAnalysis()
        }
        .onReceive(NotificationCenter.default.publisher(for: .revealProjectInFinder)) { _ in
            revealProjectRootInFinder()
        }
        .modifier(RunConfigurationObserverModifier(
            isEditorPresented: $showRunConfigurationEditor,
            runSelectedConfiguration: launchPreferredRunConfiguration
        ))
        .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar)) { _ in
            showLLMPanel.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleFileSidebar)) { _ in
            showFileSidebar.toggle()
        }
        .modifier(DebugObserversModifier(
            debugBar: $debugBar,
            isDebugging: debugManager.isDebugging,
            showSessionPane: $showSessionPane,
            showTerminal: $showTerminal,
            bottomPanelTab: $bottomPanelTab,
            layoutPreference: $layoutPreference,
            onPlay: triggerDebugForActiveFile
        ))
    }

    var bodyWithPaletteCommandHandlers: some View {
        bodyWithPanelCommandObservers
        .onReceive(NotificationCenter.default.publisher(for: .symbolSearch)) { _ in
            showSymbolSearch.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .projectDiff)) { _ in
            showProjectDiff.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .manageWorktrees)) { _ in
            presentManageWorktrees()
        }
        .onReceive(NotificationCenter.default.publisher(for: .extensionBrowser)) { _ in
            showExtensionBrowser.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .commandPalette)) { _ in
            commandPaletteMode = .files
            showCommandPalette = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .actionPalette)) { _ in
            commandPaletteMode = .actions
            showCommandPalette = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .openCanvas)) { note in
            openOrCreateCanvas(from: note.userInfo?["path"] as? String, createIfMissing: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .createCanvas)) { note in
            openOrCreateCanvas(from: note.userInfo?["path"] as? String, createIfMissing: true)
        }
    }

    /// The panel opens on the terminal it already has; only a visible terminal
    /// gets another tab.
    func openTerminalTab() {
        if showTerminal, bottomPanelTab == .terminal {
            terminalTabManager.addSession()
        } else {
            showTerminal = true
            bottomPanelTab = .terminal
        }
    }

    /// Asks before spending tokens. With nothing left to analyze, the
    /// workbench shows what the assistant already knows.
    func reviewConventionAnalysis() {
        guard fileSystem.rootPath != nil else { return }
        if enrichmentEstimate != nil, !isEnriching {
            activeEditorAlert = .enrichment
        } else {
            showAgentContextWorkbench = true
        }
    }

    func openHarnNotebookFromCommand() {
        // The notebook opens immediately; configuring it stages provider
        // credentials, which blocks on the keychain and must not hold the
        // click (bc#6609).
        showHarnNotebook = true
        Task { await harnNotebookRunner.configure(from: conversation) }
    }

    var bodyWithEnrichmentPrompt: some View {
        bodyWithFileHandlers
        .onReceive(RepoScanner.shared.$scanResult) { _ in
            checkEnrichmentNeeded()
        }
        .onChange(in: RepoScanner.shared, of: \.isScanning) { isScanning in
            if !isScanning { checkEnrichmentNeeded() }
        }
    }

    private func dismissEnrichmentPrompt() {
        if activeEditorAlert == .enrichment { activeEditorAlert = nil }
    }

    func checkEnrichmentNeeded() {
        guard let result = RepoScanner.shared.scanResult,
              let root = fileSystem.rootPath else {
            enrichmentEstimate = nil
            enrichmentReadinessStatus = .hidden
            dismissEnrichmentPrompt()
            return
        }
        let intake = ProjectIntakeStatus.capture(projectRoot: root, scanResult: result)
        guard intake.shouldAttemptEnrichment else {
            enrichmentEstimate = nil
            enrichmentReadinessStatus = .hidden
            dismissEnrichmentPrompt()
            return
        }
        let estimate = DirectoryMetadataEnricher.estimateCost(scanResult: result, projectRoot: root)
        guard estimate.directories > 0 else {
            enrichmentEstimate = nil
            enrichmentReadinessStatus = .hidden
            dismissEnrichmentPrompt()
            return
        }
        enrichmentEstimate = estimate
        enrichmentReadinessStatus = ProjectContextReadinessStatus.resolve(
            intake: intake,
            hasEstimate: true
        )
        dismissEnrichmentPrompt()
    }

    func analyzeContextNow(projectRoot: String) {
        Task {
            RepoScanner.shared.configure(projectRoot: projectRoot)
            guard let result = await RepoScanner.shared.resultAfterLoadingCache() else {
                RepoScanner.shared.scan()
                NotificationManager.shared.addNotification(.info("Repo scan started"))
                return
            }
            guard fileSystem.rootPath == projectRoot else { return }
            await runEnrichment(scanResult: result, projectRoot: projectRoot)
        }
    }

    func runEnrichment(scanResult: ScanResult, projectRoot: String) async {
        guard let provider = conversation.provider else { return }
        await MainActor.run {
            isEnriching = true
            enrichmentPhase = "Analyzing conventions..."
        }
        defer {
            Task { @MainActor in
                isEnriching = false
                enrichmentPhase = "Analyzing conventions..."
            }
        }

        // Build environment with API keys and provider info so the Harn VM
        // knows which LLM provider/model to use (matches agent loop behavior)
        var llmEnv = await HarnLLMEnvironment.build(providerName: provider.harnProviderName)
        llmEnv["HARN_LLM_PROVIDER"] = provider.harnProviderName
        llmEnv["HARN_LLM_MODEL"] = provider.modelId
        llmEnv["HARN_LLM_TIMEOUT"] = "180"

        var store = DirectoryMetadataStore.load(from: projectRoot)
            ?? DirectoryMetadataStore.build(from: scanResult)
        let enricher = DirectoryMetadataEnricher(provider: provider, projectRoot: projectRoot)
        await enricher.enrich(store: &store, scanResult: scanResult, extraEnvironment: llmEnv)
        await MainActor.run {
            enrichmentPhase = "Saving metadata..."
        }
        store.compact()
        do {
            // Away from the main thread, because a save waits while another program uses the files.
            try await Task.detached { [store] in try store.save(to: projectRoot) }.value
        } catch {
            await MainActor.run {
                NotificationManager.shared.addNotification(
                    .error("Burin couldn't save what it learned about this project. Analyze it again to retry.")
                )
            }
            contentViewObserversLogger.error("Failed to save enrichment metadata for \(projectRoot, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
