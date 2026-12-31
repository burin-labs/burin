//
//  EditorView+Subviews.swift
//  burin
//

import SwiftUI
import LSPClient
import BurinCore
import CanvasCore

struct EditorView: View {
    var initialProjectPath: String?
    var launchOptions: FirstRunLaunchOptions

    @ObservedObject var themeManager = ThemeManager.shared
    @StateObject var fileSystem = FileSystemModel()
    @StateObject var conversation = ConversationManager()
    @ObservedObject var worktreeSyncStatusStore = WorktreeSyncStatusStore.shared
    @StateObject var secrets = SecretsManager.shared
    @StateObject var gitService = GitService()
    @StateObject var codeReviewService = CodeReviewService()
    @StateObject var pairReviewService = PairReviewService()
    @StateObject var modelRegistry = ModelRegistry.shared
    @StateObject var lspManager = LSPManager.shared

    @State var selectedFilePath: String?
    @State var highlightedDirectoryPath: String?
    @State var openDocuments: [String: DocumentModel] = [:]
    @State var openTabPaths: [String] = []
    @State var pinnedTabPaths: Set<String> = []
    @State var previewTabPath: String?
    @State var showSettings = false
    @State var settingsDestination: SettingsDestination = .defaultSettings
    @State var showAbout = false
    @State var showCommandPalette = false
    @State var commandPaletteMode: PaletteMode = .files
    @State var showProjectSearch = false
    @State var showSymbolSearch = false
    @State var showLoadSkillPicker = false
    @State var showAgentContextWorkbench = false
    /// Settings asked for the workbench; it opens once the Settings sheet is gone.
    @State var openWorkbenchAfterSettings = false
    @State var showHypothesisCapture = false
    @State var hypothesisCaptureDraft = HumanHypothesisDraft()
    @State var showAddHookSheet = false
    @State var pendingAddRootRequest: WorkspaceRootMountRequest?
    @State var pendingReanchorRequest: WorkspaceReanchorRequest?
    @State var tabBarOverflows = false
    @State var projectLandingSuggestions: [String] = []
    /// True while a project open is still running its off-actor scans, so the
    /// landing screen can say so instead of the window looking hung (bc#6610).
    @State var isOpeningProject = false
    /// The workspace `configureConversation()` last ran for. Re-entering a view
    /// branch — an agent-first toggle, say — is not a reason to run it again.
    @State var configuredConversationRoot: String?

    // Unsaved changes confirmation for tab close
    @State var activeEditorAlert: EditorAlert?
    @State var tabCloseRequest: TabCloseRequest?
    @State var showFirstSavePrompt = false
    @State var firstSaveDraftPath: String?
    @State var firstSaveFileName: String = ""
    @State var firstSaveShouldCloseAfter = false

    // Crash recovery
    @State var showRecoveryPrompt = false
    @State var recoverableFiles: [RecoverableFile] = []

    // Directory metadata enrichment
    @State var enrichmentEstimate: DirectoryMetadataEnricher.CostEstimate?
    @State var enrichmentReadinessStatus: ProjectContextReadinessStatus = .hidden
    @State var isEnriching = false
    @State var enrichmentPhase: String = "Analyzing conventions..."

    @State var bottomPanelTab: BottomPanelTab = .terminal

    enum BottomPanelTab { case terminal, problems, output }
    private static let initialLayout = LayoutPreference.load()
    @State var fileTreeWidth: CGFloat = EditorView.initialLayout.fileTreeWidth
    @State var llmPanelWidth: CGFloat = EditorView.initialLayout.llmPanelWidth
    @State var terminalHeight: CGFloat = EditorView.initialLayout.terminalHeight
    @State var showTerminal: Bool = EditorView.initialLayout.showTerminal
    @StateObject var terminalTabManager = TerminalTabManager()
    @State var showLLMPanel: Bool = EditorView.initialLayout.showLLMPanel
    @State var showMarkdownPreview = false
    @StateObject var diagnosticsManager = DiagnosticsManager.shared
    @StateObject var pendingEditsManager = PendingEditsManager.shared
    @StateObject var notificationManager = NotificationManager.shared
    @StateObject var ambientAdvisor = AmbientAdvisorController()
    @State var ambientAdvisorQuietRefreshTask: Task<Void, Never>?
    @State var showNotifications = false
    @State var showGitCommit = false
    @State var showDiffView = false
    @State var cursorLine = 1
    @State var cursorColumn = 1
    /// Per-tab cursor line positions for workspace state persistence.
    @State var tabCursorPositions: [String: Int] = [:]
    @State var currentScope: String?
    /// Cached pragma markers per file path (invalidated on file save)
    @State var pragmaCache: [String: [(line: Int, name: String)]] = [:]
    @StateObject var splitState = EditorSplitState()
    @StateObject var recentProjects = RecentProjectsManager.shared
    @StateObject var projectState = ProjectStateManager.shared
    @StateObject var harnSidebarStore = HarnOrchestratorSidebarStore()
    @StateObject var workflowProposalStore = WorkflowProposalSidebarStore()
    @StateObject var crystallizationInboxStore = CrystallizationInboxStore()
    @StateObject var sliceService = FlowSliceService()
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
    @State var selectedPR: GitHubPR?
    @StateObject var gitHubService = GitHubService.shared
    @State var mergeConflictSessions: [String: MergeConflictSession] = [:]

    // Multibuffer state
    @State var openMultibuffers: [MultibufferDocument] = []
    @State var activeMultibufferId: UUID?

    // Canvas state
    @State var openCanvases: [CanvasViewModel] = []
    @State var activeCanvasId: String?
    @State var canvasStore: CanvasStore?

    // Burin Home state
    @StateObject var dashboardHomeViewModel = DashboardViewModel()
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

    // ACP bridge
    @StateObject var acpBridge = ACPBridge.shared

    // Auto-save
    @StateObject var autoSaveService = AutoSaveService.shared

    // Harn notebook
    @State var showHarnNotebook = false
    @StateObject var harnNotebook = HarnNotebook()
    @StateObject var harnNotebookRunner = HarnNotebookRunner()

    // Performance overlay (developer HUD: RAM/CPU/LSP/parse-times/tokens)
    @AppStorage("burin_showPerformanceOverlay") var showPerformanceOverlay: Bool = false
    @StateObject var performanceMonitor = PerformanceMonitorService.shared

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
        initialProjectPath: String? = nil,
        launchOptions: FirstRunLaunchOptions = .current
    ) {
        self.initialProjectPath = initialProjectPath
        self.launchOptions = launchOptions
        let shouldShowFirstRunWizard = launchOptions.demoRequested
            || FirstRunWizardStore.standard.shouldPresentOnLaunch
        self._showFirstRunWizard = State(initialValue: shouldShowFirstRunWizard)
        self._showOnboarding = State(
            initialValue: !shouldShowFirstRunWizard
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

    var body: some View {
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
                        Task { await saveDocument(at: closingPath, closeAfterSave: true) }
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
    }

    private var editorModeContainer: some View {
        VStack(spacing: 0) {
            editorModeContent
        }
        .approvalSheet(observer: conversation.approvalObserver)
        .navigationTitle(windowTitle)
        .background(MainWindowChrome(
            representedPath: selectedFilePath ?? fileSystem.rootPath,
            backgroundColor: colors.panelBackground
        ))
        .onReceive(NotificationCenter.default.publisher(for: .showAbout)) { _ in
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
        .onReceive(NotificationCenter.default.publisher(for: .toggleAgentMode)) { _ in
            isAgentMode = SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled)
        }
    }

    private var editorContentWithZoomCommands: some View {
        editorModeContainer
        .onReceive(NotificationCenter.default.publisher(for: .zoomIn)) { _ in
            themeManager.adjustAllFontScales(by: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .zoomOut)) { _ in
            themeManager.adjustAllFontScales(by: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .zoomReset)) { _ in
            themeManager.resetAllFontScales()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openRepoWithHandoff)) { _ in
            handleOpenHandoffCommandSelection()
        }
    }

    private var editorContentWithLayoutPersistence: some View {
        editorContentWithZoomCommands
        .onChange(of: fileTreeWidth) { saveLayoutDimensions() }
        .onChange(of: llmPanelWidth) { saveLayoutDimensions() }
        .onChange(of: terminalHeight) { saveLayoutDimensions() }
        .onChange(of: showTerminal) { saveLayoutDimensions() }
        .onChange(of: showLLMPanel) { saveLayoutDimensions() }
        .onChange(of: projectSidebarTab) { _, newValue in
            if newValue != .files {
                fileTreeWidth = max(fileTreeWidth, 420)
            }
        }
        .onChange(of: selectedFilePath) { oldPath, newPath in
            handleSelectedFileSelectionChange(from: oldPath, to: newPath)
        }
    }

    /// Persist current panel dimensions and visibility to LayoutPreference.
    /// Debounced to avoid encoding JSON on every pixel of a drag gesture.
    private func saveLayoutDimensions() {
        layoutPreference.fileTreeWidth = fileTreeWidth
        layoutPreference.llmPanelWidth = llmPanelWidth
        layoutPreference.terminalHeight = terminalHeight
        layoutPreference.showTerminal = showTerminal
        layoutPreference.showLLMPanel = showLLMPanel
        Self.debouncedSave(layoutPreference)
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
