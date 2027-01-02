//
//  EditorView+Subviews.swift
//  burin
//

import SwiftUI
import LSPClient
import BurinCore
import BurinServices
import CanvasCore

struct EditorView: View {
    var launchOptions: FirstRunLaunchOptions

    /// Held, not observed: see `EditorServices`.
    @StateObject var services: EditorServices

    // Observed, because the window's structure depends on them and they
    // change rarely.
    @ObservedObject var themeManager = ThemeManager.shared
    @StateObject var fileSystem: FileSystemModel
    @StateObject var codeReviewService = CodeReviewService()
    @StateObject var pairReviewService = PairReviewService()

    @State var highlightedDirectoryPath: String?
    @State var openTabPaths: [String] = []
    @State var pinnedTabPaths: Set<String> = []
    @State var previewTabPath: String?
    @State var showAbout = false
    @State var showCommandPalette = false
    @State var commandPaletteMode: PaletteMode = .files
    @State var showProjectSearch = false
    @State var showSymbolSearch = false
    @State var showLoadSkillPicker = false
    @State var showAgentContextWorkbench = false
    @State var showHypothesisCapture = false
    @State var hypothesisCaptureDraft = HumanHypothesisDraft()
    @State var showAddHookSheet = false
    @State var pendingAddRootRequest: WorkspaceRootMountRequest?
    @State var pendingReanchorRequest: WorkspaceReanchorRequest?
    @State var tabBarOverflows = false
    /// Whether the run menu gives its "No configuration" text up for the tabs.
    @State var isRunMenuCompact = false
    @State var runMenuTextWidth: CGFloat = 0
    @State var projectLandingSuggestions: [String] = []
    /// True while a project open is still running its off-actor scans, so the
    /// landing screen can say so instead of the window looking hung (bc#6610).
    var isOpeningProject: Bool { opening != nil }
    /// The project open still running. A later one takes its place, and only
    /// its own handler ends it.
    @State var opening: UUID?
    /// The project whose last tabs are back.
    @State var restoredRoot: String?
    /// The workspace `configureConversation()` last ran for. Re-entering a view
    /// branch — an agent-first toggle, say — is not a reason to run it again.
    @State var configuredConversationRoot: String?

    // Unsaved changes confirmation for tab close
    @State var activeEditorAlert: EditorAlert?
    @State var tabCloseRequest: TabCloseRequest?

    // Crash recovery
    @State var recoverableFiles: [RecoverableFile] = []

    // Directory metadata enrichment
    @State var enrichmentEstimate: DirectoryMetadataEnricher.CostEstimate?
    @State var enrichmentReadinessStatus: ProjectContextReadinessStatus = .hidden
    @State var enrichmentCheckTask: Task<Void, Never>?
    @State var isEnriching = false
    @State var enrichmentPhase: String = "Analyzing conventions..."

    @State var bottomPanelTab: BottomPanelTab = .terminal

    enum BottomPanelTab { case terminal, problems, output }
    static var initialLayout = LayoutPreference.load()
    @State var showFileSidebar: Bool = EditorView.initialLayout.showFileSidebar
    @State var showTerminal: Bool = EditorView.initialLayout.showTerminal
    @State var showLLMPanel: Bool = EditorView.initialLayout.showLLMPanel
    @State var showMarkdownPreview = false
    @State var ambientAdvisorQuietRefreshTask: Task<Void, Never>?
    @State var ambientAdvisorRefreshTask: Task<Void, Never>?
    @State var showNotifications = false
    @State var showGitCommit = false
    @State var showDiffView = false
    // History changes only drive the breadcrumb bar's back/forward controls. Keep
    // the reference in State so pushes do not invalidate the full editor tree.
    @State var navigationHistory = NavigationHistory()
    @State var suppressSelectionHistoryTracking = false
    let workspaceManager = WorkspaceStateManager.shared
    @State var isAgentMode: Bool = SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled)
    @AppStorage(DispatcherModeSettings.enabledDefaultsKey) var dispatcherModeToggle: Bool = false
    @State var layoutPreference: LayoutPreference = LayoutPreference.load()
    @StateObject var debugManager = DebugManager.shared
    @State var showDebugSidebar = false
    @State var showDebugLaunch = false
    @State var debugBar = DebugBarVisibility(staysVisible: EditorView.initialLayout.keepDebugBarVisible)
    @State var showSessionPane: Bool = EditorView.initialLayout.showSessionPane
    @State var sessionPaneWidth: CGFloat = EditorView.initialLayout.sessionPaneWidth
    /// When true, DebugTaskPromptSheet is presented over the editor.
    @State var showDebugPromptSheet: Bool = false
    /// Non-Harn debug: install sheet for a missing adapter.
    @State var pendingInstallConfig: DAPLanguageConfig?
    /// Non-Harn debug: launch-config editor for languages needing a
    /// built artifact path (Rust/Go/C/C++/Swift).
    @State var pendingLaunchEditorConfig: DAPLanguageConfig?
    @State var showPRPanel = false
    @State var mergeConflictSessions: [String: MergeConflictSession] = [:]

    // Multibuffer state
    @State var openMultibuffers: [MultibufferDocument] = []
    @State var activeMultibufferId: UUID?

    // Canvas state
    @State var openCanvases: [CanvasViewModel] = []
    @State var activeCanvasId: String?
    @State var canvasStore: CanvasStore?

    // Burin Home state
    @State var isHomeTabOpen = false
    @State var isHomeTabActive = false

    // Project diff view
    @State var showProjectDiff = false

    // Worktree management
    @State var showWorktreeManager = false
    @State var worktreeManagerStartsInCreateMode = false

    // Extension browser
    @State var showExtensionBrowser = false
    @StateObject var extensionRegistry = ExtensionRegistry.shared

    // Harn notebook
    @State var showHarnNotebook = false

    // Performance overlay (developer HUD: RAM/CPU/LSP/parse-times/tokens)
    @AppStorage("burin_showPerformanceOverlay") var showPerformanceOverlay: Bool = false

    // Onboarding
    @State var showFirstRunWizard: Bool
    @State var showOnboarding: Bool

    // New project wizard
    @State var showNewProjectWizard = false

    // Environment setup
    @State var showEnvironmentSetup = false
    @State var showRunConfigurationEditor = false
    @State var environmentIssuePrereqs: [SkillPrerequisite] = []
    @State var projectSidebarTab: ProjectSidebarTab = .files

    var colors: ThemeColors { themeManager.colors }

    init(
        launchOptions: FirstRunLaunchOptions = .current,
        services: @autoclosure @escaping () -> EditorServices = EditorServices(),
        fileSystem: @autoclosure @escaping () -> FileSystemModel = FileSystemModel()
    ) {
        self._services = StateObject(wrappedValue: services())
        self._fileSystem = StateObject(wrappedValue: fileSystem())
        self.launchOptions = launchOptions
        let shouldShowFirstRunWizard = launchOptions.demoRequested
            || launchOptions.welcomesNewUsers && FirstRunWizardStore.standard.shouldPresentOnLaunch
        self._showFirstRunWizard = State(initialValue: shouldShowFirstRunWizard)
        self._showOnboarding = State(
            initialValue: !shouldShowFirstRunWizard && launchOptions.welcomesNewUsers
                && !UserDefaults.standard.bool(forKey: "burin_hasCompletedOnboarding")
        )
    }

    var dispatcherModeEnabled: Bool {
        _ = dispatcherModeToggle
        return DispatcherModeSettings.isEnabled()
    }

    /// Names the project first, so the Window menu and Mission Control tell
    /// two projects apart before they tell two files apart.
    var windowTitle: String {
        MainWindowTitle.text(
            projectName: fileSystem.rootPath == nil ? nil : fileSystem.projectName,
            filePath: selectedFilePath
        )
    }

    var unsavedAlertPath: String? { tabCloseRequest?.paths.first }

    #if DEBUG
    /// How often the window's root body ran. Tests assert that caret moves,
    /// streamed replies and divider drags leave it alone.
    static var bodyEvaluations = 0
    #endif

    var body: some View {
        #if DEBUG
        Self.bodyEvaluations += 1
        #endif
        let alert = activeEditorAlert
        let closingPath = unsavedAlertPath
        return editorContentWithLayoutPersistence
        .alert(alert == .saveChanges
               ? L10n.Dialog.saveChangesQuestion(closingPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "this file")
               : "Analyze codebase conventions?",
               isPresented: Binding(get: { activeEditorAlert != nil }, set: { if !$0 { activeEditorAlert = nil } })) {
            if alert == .saveChanges {
                Button(L10n.Dialog.save) {
                    if let closingPath {
                        // Once this alert is gone, because a save panel may open.
                        RunLoop.main.perform {
                            MainActor.assumeIsolated { saveDocument(at: closingPath, closeAfterSave: true) }
                        }
                    }
                }
                Button(L10n.Dialog.dontSave, role: .destructive, action: discardTabAndContinue)
                Button(L10n.Dialog.cancel, role: .cancel, action: cancelTabClosures)
            } else {
                Button("Analyze") {
                    guard let root = fileSystem.rootPath,
                          let result = RepoScanner.shared.scanResult else { return }
                    Task { await runEnrichment(scanResult: result, projectRoot: root) }
                }
                Button("Not now", role: .cancel) {}
            }
        } message: {
            if alert == .saveChanges {
                Text("Your changes will be lost if you don\u{2019}t save them.")
            } else if let est = enrichmentEstimate {
                let total = est.inputTokens + est.outputTokens
                let cost = Double(total) / 1_000_000 * 3.0
                let parts = [
                    est.testDirectories > 0 ? "\(est.testDirectories) test" : nil,
                    est.sourceDirectories > 0 ? "\(est.sourceDirectories) source" : nil
                ].compactMap { $0 }
                let dirDesc = parts.joined(separator: " and ") + " \(est.directories == 1 ? "directory" : "directories")"
                Text("Burin can analyze \(dirDesc) to learn your project's conventions, patterns, and file templates.\n\nEstimated usage: ~\(total) tokens ($\(String(format: "%.3f", cost)))")
            }
        }
        .environment(\.projectWindowServices, services)
    }

    private var editorModeContainer: some View {
        VStack(spacing: 0) {
            editorModeContent
        }
        .approvalSheet(observer: conversation.approvalObserver)
        .background(MainWindowChrome(
            title: windowTitle,
            representedPath: selectedFilePath ?? fileSystem.rootPath,
            backgroundColor: colors.panelBackground,
            headersFillTitleBar: !isAgentMode,
            documents: openDocuments,
            buttonSpace: services.windowButtonSpace,
            conversation: conversation,
            didMove: { [weak services, weak fileSystem] in
                services?.fileSystem = fileSystem
                services?.window = $0
            },
            mayClose: { [weak services] in services?.mayCloseWindow() ?? true },
            willClose: { [weak services] in services?.windowWillClose() }
        ))
        .onAppear {
            fileSystem.mayLeaveProject = { [weak services = self.services] in
                services?.mayLeaveProject(keepsReply: $0) ?? true
            }
        }
        .onReceive(openDocuments.renames) { followRename(from: $0.from, to: $0.to) }
        .onReceive(NotificationCenter.default.publisher(for: .settingsDidClose)) { _ in
            checkEnrichmentNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .layoutPreferenceDidSave)) { _ in
            adoptPanePositions()
        }
        .onWindowCommand(.showAbout) { _ in
            showAbout = true
        }
    }

    @ViewBuilder
    private var editorModeContent: some View {
        if isAgentMode {
            agentModeContent
        } else {
            nonAgentModeContent
        }
    }

    private var nonAgentModeContent: some View {
        bodyWithAIHandlers
        // The pane headers are the title bar.
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: .toggleAgentMode)) { _ in
            isAgentMode = SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled)
        }
    }

    /// What opens projects and keeps work, in the editor and in agent mode.
    private var editorContentWithProjectCommands: some View {
        editorModeContainer
        .preferredColorScheme(themeManager.activeScheme.swiftUIColorScheme)
        .onWindowCommand(.openFolder) { _ in
            fileSystem.openFolderDialog()
        }
        .onWindowCommand(.openRecentProject) { notification in
            if let path = notification.userInfo?["path"] as? String {
                fileSystem.openFolder(at: path)
            }
        }
        .onWindowCommand(.newProject) { _ in
            showNewProjectWizard = true
        }
        .sheet(isPresented: $showNewProjectWizard) {
            NewProjectWizardView(colors: colors) { projectPath in
                fileSystem.openFolder(at: projectPath)
            }
        }
        .sheet(isPresented: $showAbout) { AboutView() }
        // Captured here: read only inside the sheet, the list was still empty
        // when the sheet came up, and there was nothing to restore.
        .sheet(isPresented: Binding { !recoverableFiles.isEmpty } set: { if !$0 { recoverableFiles = [] } }) { [recoverableFiles] in
            RecoveryPromptView(
                files: recoverableFiles,
                warning: { $0.warning(openDocuments: OpenDocuments.everywhere) },
                onRestore: {
                    // Agent mode has no tabs to show them in.
                    if isAgentMode { disableAgentMode() }
                    restoreRecoveredFiles($0, of: recoverableFiles)
                },
                onDiscard: { CrashCopies.shared.discard(recoverableFiles) }
            )
        }
        // Also when another window on this project has answered.
        .onReceive(CrashCopies.shared.answered) { answered in
            recoverableFiles.removeAll { answered.contains($0.copy) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceTrustGranted)) { note in
            // A turn's trust card was answered Trust; the window follows.
            guard let root = note.object as? String, root == fileSystem.rootPath else { return }
            fileSystem.trustCurrentWorkspace()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            // Save conversation state on app quit
            if let id = conversation.savedChatID {
                conversation.chatHistory.flushPendingSave()
                let children = SubagentCheckpointBuilder.checkpointChildren(
                    trace: conversation.runtimeState.pipelineTrace,
                    transcriptStore: conversation.transcriptStore,
                    existing: conversation.chatHistory.conversation(id: id)?.children
                )
                conversation.chatHistory.saveEntriesImmediately(
                    conversation.entries,
                    for: id,
                    tokenCount: conversation.runtimeState.estimatedTokensUsed,
                    lastRunRecordPath: conversation.runtimeState.pipelineTrace?.runRecord?.absolutePath,
                    children: children
                )
            }
        }
    }

    private var editorContentWithHandoffCommand: some View {
        editorContentWithProjectCommands
        .onWindowCommand(.openRepoWithHandoff) { _ in
            handleOpenHandoffCommandSelection()
        }
    }

    private var editorContentWithLayoutPersistence: some View {
        editorContentWithHandoffCommand
        .environment(\.codeDestination, services.codeDestination)
        // Once per drag, after it settles: saving updates window state.
        .onReceive(paneSizes.objectWillChange.debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)) { _ in
            saveLayoutDimensions()
        }
        .onChange(of: showFileSidebar) { saveLayoutDimensions() }
        .onChange(of: showTerminal) { saveLayoutDimensions() }
        .onChange(of: showLLMPanel) { saveLayoutDimensions() }
        .onChange(of: selectedFilePath) { oldPath, newPath in
            handleSelectedFileSelectionChange(from: oldPath, to: newPath)
        }
    }

    /// Persist current panel dimensions and visibility to LayoutPreference.
    private func saveLayoutDimensions() {
        layoutPreference.fileTreeWidth = paneSizes.fileTree
        layoutPreference.llmPanelWidth = paneSizes.assistant
        layoutPreference.terminalHeight = paneSizes.terminal
        layoutPreference.showFileSidebar = showFileSidebar
        layoutPreference.showTerminal = showTerminal
        layoutPreference.showLLMPanel = showLLMPanel
        Self.debouncedSave(layoutPreference)
    }

    /// Settings can move a pane while this window is open.
    private func adoptPanePositions() {
        let saved = LayoutPreference.load()
        guard !layoutPreference.hasSamePanePositions(as: saved) else { return }
        layoutPreference.fileTreePosition = saved.fileTreePosition
        layoutPreference.llmPanelPosition = saved.llmPanelPosition
        layoutPreference.terminalPosition = saved.terminalPosition
        layoutPreference.debugSidebarPosition = saved.debugSidebarPosition
        // Settings wrote the sizes it read when it opened.
        saveLayoutDimensions()
    }

    private static var saveWorkItem: DispatchWorkItem?
    private static func debouncedSave(_ pref: LayoutPreference) {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { pref.save() }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
}

#Preview {
    EditorView()
}
