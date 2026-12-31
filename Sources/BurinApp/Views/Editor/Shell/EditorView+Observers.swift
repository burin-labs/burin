//
//  EditorView+Observers.swift
//  burin
//
//  Observer and file handler view modifiers for EditorView.
//

import SwiftUI
import LSPClient
import BurinCore
import CanvasCore
import os

private let contentViewObserversLogger = Logger(subsystem: "com.burin.code", category: "ContentViewObservers")

private struct DiffReviewSheetModifier: ViewModifier {
    @ObservedObject var reviewState: ConversationReviewState

    func body(content: Content) -> some View {
        content.sheet(isPresented: $reviewState.showDiffReview) {
            UnifiedDiffReviewView(editsManager: PendingEditsManager.shared)
        }
    }
}

extension EditorView {
    var onboardingSheetBinding: Binding<Bool> {
        Binding(
            get: { showFirstRunWizard || showOnboarding },
            set: { isPresented in
                if !isPresented {
                    showFirstRunWizard = false
                    showOnboarding = false
                }
            }
        )
    }

    @ViewBuilder
    var onboardingSheet: some View {
        if showFirstRunWizard {
            FirstRunWizardView(
                demoRequested: launchOptions.demoRequested,
                openDemo: runFirstRunDemo,
                onFinished: {
                    showFirstRunWizard = false
                    showOnboarding = false
                }
            )
        } else {
            OnboardingView(themeManager: themeManager)
        }
    }

    var worktreeManagerSheet: some View {
        WorktreeManagerView(
            gitService: gitService,
            initiallyShowingCreateForm: worktreeManagerStartsInCreateMode,
            onDidChangeWorktrees: handleWorktreeManagerDidChangeWorktrees
        )
        .onDisappear(perform: resetWorktreeManagerPresentationMode)
    }

    var bodyWithEventObservers: some View {
        bodyWithTerminationObserver
    }

    private var bodyWithSelectionObservers: some View {
        mainContent
        .onChange(of: selectedFilePath) { _, newPath in
            if let path = newPath {
                openFile(at: path)
                splitState.selectFile(path)
            }
            conversation.activeFilePath = newPath
            EditorStateProvider.shared.activeFilePath = newPath
            EditorStateProvider.shared.openTabPaths = openTabPaths
            if let path = newPath {
                EditorStateProvider.shared.recordRecentlyOpened(path)
            }
            if let path = newPath {
                LSPContextProvider.shared.refresh(filePath: path)
            } else {
                LSPContextProvider.shared.clear()
            }
            saveWorkspaceState()
            publishAutomationSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitEditorRight)) { _ in
            splitState.split(direction: .horizontal)
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitEditorDown)) { _ in
            splitState.split(direction: .vertical)
        }
    }

    private var bodyWithWorkspaceObservers: some View {
        bodyWithSelectionObservers
        .onReceive(fileSystem.$workspace) { workspace in
            observeProjectBinding(workspace)
            submitAutomationPromptOnProjectOpen(workspace)
        }
        .onChange(of: fileSystem.workspace) { oldWorkspace, newWorkspace in
            Task { await handleWorkspaceChanged(oldWorkspace: oldWorkspace, newWorkspace: newWorkspace) }
        }
        .onChange(in: gitService, of: \.worktrees) { worktrees in
            syncWorkspaceWorktreesFromGitService(worktrees)
        }
        .onChange(of: fileSystem.workspaceTrustLevel) { _, _ in
            Task { await handleWorkspaceTrustChanged() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceTrustGranted)) { note in
            // A turn's trust card was answered Trust; the window follows.
            guard let root = note.object as? String, root == fileSystem.rootPath else { return }
            fileSystem.trustCurrentWorkspace()
        }
    }

    private var bodyWithPersistenceObservers: some View {
        bodyWithWorkspaceObservers
        .onChange(of: openTabPaths) { _, newValue in
            handleOpenTabPathsChanged(newValue)
        }
        .onChange(of: showTerminal) { _, newValue in
            handleWorkspaceChromeChanged(newValue)
        }
        .onChange(of: showLLMPanel) { _, newValue in
            handleWorkspaceChromeChanged(newValue)
        }
        .onChange(of: fileSystem.expandedDirectoryPaths) { _, newValue in
            handleExpandedDirectoriesChanged(newValue)
        }
        .onChange(in: secrets, of: \.anthropicAPIKey) { _ in Task { await configureConversation() } }
        .onChange(in: modelRegistry, of: \.selectedModelId) { _ in Task { await configureConversation() } }
        .task { await handleContentAppear() }
    }

    private var bodyWithTerminationObserver: some View {
        bodyWithPersistenceObservers
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            // Save conversation state on app quit
            if let id = ChatHistoryService.shared.activeConversationId {
                ChatHistoryService.shared.flushPendingSave()
                let children = SubagentCheckpointBuilder.checkpointChildren(
                    trace: conversation.runtimeState.pipelineTrace,
                    transcriptStore: conversation.transcriptStore,
                    existing: ChatHistoryService.shared.conversation(id: id)?.children
                )
                ChatHistoryService.shared.saveEntriesImmediately(
                    conversation.entries,
                    for: id,
                    tokenCount: conversation.runtimeState.estimatedTokensUsed,
                    lastRunRecordPath: conversation.runtimeState.pipelineTrace?.runRecord?.absolutePath,
                    children: children
                )
            }
        }
        .preferredColorScheme(themeManager.colorScheme.swiftUIColorScheme)
    }

    var bodyWithObservers: some View {
        bodyWithReviewAndUtilityPresentation
    }

    /// One sheet at a time: a workbench Settings asked for opens only now.
    func settingsDismissed() {
        settingsDestination = .defaultSettings
        if openWorkbenchAfterSettings {
            openWorkbenchAfterSettings = false
            showAgentContextWorkbench = true
        }
    }

    private var bodyWithSettingsPresentation: some View {
        bodyWithEventObservers
        .sheet(isPresented: $showSettings, onDismiss: settingsDismissed, content: {
            SettingsView(
                themeManager: themeManager,
                secrets: secrets,
                modelRegistry: modelRegistry,
                conversation: conversation,
                destination: settingsDestination
            )
        })
        .onChange(of: showSettings) { _, isShowing in
            if !isShowing {
                layoutPreference = LayoutPreference.load()
                checkEnrichmentNeeded()
            }
        }
        .sheet(isPresented: $showAbout) { AboutView() }
        .sheet(isPresented: onboardingSheetBinding) {
            onboardingSheet
        }
        .sheet(isPresented: $showNewProjectWizard) {
            NewProjectWizardView(colors: colors) { projectPath in
                fileSystem.openFolder(at: projectPath)
            }
        }
        .sheet(isPresented: $showEnvironmentSetup) {
            EnvironmentSetupSheet(prerequisites: environmentIssuePrereqs, colors: colors)
        }
        .sheet(isPresented: $showHarnNotebook) {
            HarnNotebookView(notebook: harnNotebook, runner: harnNotebookRunner)
                .frame(minWidth: 700, minHeight: 500)
        }
    }

    private var bodyWithSavePresentation: some View {
        bodyWithSettingsPresentation
        .sheet(isPresented: $showFirstSavePrompt) {
            FirstSavePromptView(
                fileName: $firstSaveFileName,
                onCancel: {
                    cancelTabClosures()
                    showFirstSavePrompt = false
                    firstSaveDraftPath = nil
                    firstSaveShouldCloseAfter = false
                },
                onSubmit: {
                    Task { await completeFirstSavePrompt() }
                }
            )
        }
        .sheet(isPresented: $showGitCommit) {
            GitCommitView(gitService: gitService)
        }
        .sheet(isPresented: $showAddHookSheet) {
            if let root = fileSystem.rootPath {
                HookAuthoringSheetView(projectRoot: root)
            }
        }
        .sheet(item: $pendingAddRootRequest) { request in
            WorkspaceAddRootConfirmationSheet(
                request: request,
                onCancel: { pendingAddRootRequest = nil },
                onConfirm: { mode in confirmAddRootRequest(request, mode: mode) }
            )
        }
        .sheet(item: $pendingReanchorRequest) { request in
            WorkspaceReanchorConfirmationSheet(
                currentPath: fileSystem.workspace?.primary.path ?? conversation.projectRoot,
                request: request,
                onCancel: { pendingReanchorRequest = nil },
                onConfirm: { carryConversation, compactTranscript in
                    confirmReanchorRequest(
                        request,
                        carryConversation: carryConversation,
                        compactTranscript: compactTranscript
                    )
                }
            )
        }
    }

    private var bodyWithContextPresentation: some View {
        bodyWithSavePresentation
        .sheet(isPresented: $showAgentContextWorkbench) {
            if let root = fileSystem.rootPath {
                AgentContextWorkbenchView(
                    projectRoot: root,
                    onAnalyzeNow: { analyzeContextNow(projectRoot: root) },
                    onRetryGaps: { analyzeContextNow(projectRoot: root) }
                )
            }
        }
        .sheet(isPresented: $showHypothesisCapture) {
            if let root = fileSystem.rootPath {
                HumanHypothesisCaptureSheet(
                    projectRoot: root,
                    initialDraft: hypothesisCaptureDraft,
                    onSaved: { record in
                        NotificationManager.shared.addNotification(.success("Captured hypothesis", detail: record.title))
                    }
                )
            }
        }
    }

    private var bodyWithDiffPresentation: some View {
        bodyWithContextPresentation
        .sheet(isPresented: $showDiffView) {
            diffViewSheet
        }
        .sheet(isPresented: $showProjectDiff) {
            if let root = fileSystem.rootPath {
                ProjectDiffView(
                    gitService: gitService,
                    themeManager: themeManager,
                    projectRoot: root,
                    onOpenFile: { path, _ in
                        showProjectDiff = false
                        openFile(at: path)
                        selectedFilePath = path
                    }
                )
            }
        }
    }

    private var bodyWithReviewAndUtilityPresentation: some View {
        bodyWithDiffPresentation
        .sheet(isPresented: $codeReviewService.showReviewPanel) {
            CodeReviewResultsView(result: $codeReviewService.reviewResult)
        }
        .sheet(isPresented: $pairReviewService.showReviewPanel) {
            PairReviewResultView(result: pairReviewService.reviewResult ?? "")
        }
        .sheet(isPresented: $showExtensionBrowser) {
            ExtensionBrowserView(
                extensionRegistry: extensionRegistry,
                themeManager: themeManager,
                projectRoot: fileSystem.rootPath
            )
        }
        .sheet(isPresented: $showWorktreeManager) {
            worktreeManagerSheet
        }
        .sheet(isPresented: $showRecoveryPrompt) {
            RecoveryPromptView(
                files: recoverableFiles,
                onRestore: { filesToRestore in
                    restoreRecoveredFiles(filesToRestore)
                    UnsavedChangesManager.shared.clearCache()
                    CrashDetectionService.shared.clearCrashFlag()
                    recoverableFiles = []
                },
                onDiscard: {
                    UnsavedChangesManager.shared.suppressCaching()
                    discardRecoveredFiles(recoverableFiles)
                    UnsavedChangesManager.shared.clearCache()
                    CrashDetectionService.shared.clearCrashFlag()
                    recoverableFiles = []
                }
            )
        }
        .modifier(DiffReviewSheetModifier(reviewState: conversation.reviewState))
        .onReceive(NotificationCenter.default.publisher(for: .openAgentReview)) { _ in
            conversation.reviewState.showDiffReview = true
        }
    }

}
