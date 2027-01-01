//
//  EditorView+Panels.swift
//  burin
//
//  Panel layout helpers, notification handlers, and subviews for EditorView.
//

import SwiftUI
import LSPClient
import BurinCore
import CanvasCore

extension EditorView {
    /// Shared split editor with navigation and AI fix handlers (DRY).
    var splitEditorWithNavigation: some View {
        SplitEditorView(
            splitState: splitState,
            themeManager: themeManager,
            openDocuments: openDocuments,
            selection: services.selection,
            onNavigate: { navPath, navLine in
                DispatchQueue.main.async {
                    if let current = selectedFilePath {
                        navigationHistory.push(NavigationLocation(filePath: current, line: caret.line))
                    }
                    openToType(navPath)
                    navigationHistory.push(NavigationLocation(filePath: navPath, line: navLine))
                }
                if let line = navLine {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        NotificationCenter.default.post(
                            name: .editorScrollToLine,
                            object: nil,
                            userInfo: ["line": line, "filePath": navPath]
                        )
                    }
                }
            },
            onFixWithAI: { filePath, line, diagnostic in
                conversation.requestFix(filePath: filePath, line: line, diagnostic: diagnostic)
            }
        )
    }

    /// Whether file tree is on the left (default) or right
    private var fileTreeOnLeft: Bool {
        layoutPreference.fileTreePosition == .left
    }

    /// Whether LLM panel is on the right (default) or left
    private var llmPanelOnRight: Bool {
        layoutPreference.llmPanelPosition == .right
    }

    /// The panes that are open; `WorkbenchColumnLayout` decides which fit.
    private var openPanes: Set<WorkbenchColumnLayout.Pane> {
        var panes: Set<WorkbenchColumnLayout.Pane> = []
        if fileSystem.rootPath != nil, showFileSidebar { panes.insert(.fileTree) }
        if showLLMPanel { panes.insert(.agent) }
        if showDebugSidebar { panes.insert(.debugSidebar) }
        if showSessionPane { panes.insert(.sessions) }
        return panes
    }

    /// An empty window has no branch, caret or language to report.
    private var hasStatusToShow: Bool {
        fileSystem.rootPath != nil || selectedFilePath != nil
    }

    /// Shows one of the sidebar's tabs, opening the sidebar if it is hidden.
    func openSidebar(_ tab: ProjectSidebarTab) {
        showFileSidebar = true
        paneSizes.askedFor = .fileTree
        projectSidebarTab = tab
    }

    private var fileTreePanel: some View {
        RedrawBoundary(inputs: ObjectIdentifier(services)) {
            ProjectSidebarView(
                fileSystem: fileSystem,
                selection: services.selection,
                highlightedDirectoryPath: $highlightedDirectoryPath,
                orchestratorStore: harnSidebarStore,
                proposalStore: workflowProposalStore,
                taskStore: conversation.taskState,
                crystallizationStore: crystallizationInboxStore,
                sliceService: sliceService,
                selectedTab: $projectSidebarTab
            )
        }
        .equatable()
        .background(colors.panelBackground)
    }

    private var llmPanel: some View {
        VStack(spacing: 0) {
            // Panel mode toggle
            if gitHubService.isAuthenticated {
                HStack(spacing: 0) {
                    PanelModeButton(
                        title: L10n.LLMPanel.aiChat,
                        icon: "bubble.left.fill",
                        isSelected: !showPRPanel,
                        action: { showPRPanel = false }
                    )
                    .help(L10n.LLMPanelExt.aiChatPanel)

                    PanelModeButton(
                        title: L10n.LLMPanel.pullRequests,
                        icon: "arrow.triangle.pull",
                        isSelected: showPRPanel,
                        action: {
                            showPRPanel = true
                            if gitHubService.pullRequests.isEmpty, let root = fileSystem.rootPath {
                                Task {
                                    await gitHubService.detectRepo(projectRoot: root)
                                    await gitHubService.fetchPRs()
                                }
                            }
                        }
                    )
                    .help(L10n.LLMPanelExt.pullRequestsPanel)

                    Spacer()
                }
                .workbenchHeader()
                .background(BurinColors.surfaceSubtle)
                Divider()
            }

            Group {
                if showPRPanel {
                    prPanelContent
                } else if dispatcherModeEnabled {
                    DispatcherView(
                        conversation: conversation,
                        harnSidebarStore: harnSidebarStore,
                        openHitlInbox: { openSidebar(.inbox) },
                        openWorkflowInbox: { openSidebar(.inbox) },
                        onCreateTaskFromChat: { request in
                            createHomeTaskFromChat(request)
                        }
                    )
                } else {
                    RedrawBoundary(inputs: ObjectIdentifier(services)) {
                        LLMPanelView(
                            conversation: conversation,
                            harnSidebarStore: harnSidebarStore,
                            openHitlInbox: { openSidebar(.inbox) },
                            openWorkflowInbox: { openSidebar(.inbox) },
                            onCreateTaskFromChat: { request in
                                createHomeTaskFromChat(request)
                            }
                        )
                    }
                    .equatable()
                }
            }
            // Under the mode row, the panel's own header is not at the top.
            .transformEnvironment(\.windowButtonSpace) { if gitHubService.isAuthenticated { $0 = 0 } }
        }
        .background(colors.panelBackground)
        .accessibilityIdentifier("burin.llmPanel")
    }

    var mainContent: some View {
        ZStack {
            VStack(spacing: 0) {
                WorkbenchColumns(
                    sizes: paneSizes,
                    buttonSpace: services.windowButtonSpace,
                    openPanes: openPanes,
                    sessionsWidth: sessionPaneWidth,
                    fileTreeOnLeft: fileTreeOnLeft,
                    assistantOnRight: llmPanelOnRight,
                    fileTree: fileTreePanel,
                    assistant: llmPanel,
                    center: centerColumn.background(colors.editorBackground),
                    debugSidebar: ChoosingFile(selection: services.selection) {
                        DebugSidebarView(debugManager: debugManager, selectedFilePath: $0)
                    }
                    .background(colors.panelBackground),
                    sessions: AgentSessionsPane().background(colors.panelBackground)
                )

                Observing(notificationManager) { notifications in
                    if hasStatusToShow || notifications.hasErrors { statusBar }
                }
            }
            .frame(
                minWidth: MainWindowFramePolicy.minimumContentSize.width,
                minHeight: MainWindowFramePolicy.minimumContentSize.height
            )
            .overlay(alignment: .top) {
                if codeReviewService.showReviewBanner {
                    Observing(gitService) { gitService in
                        CodeReviewBannerView(
                            branchName: gitService.currentBranch,
                            onReview: {
                                codeReviewService.startReview(gitService: gitService)
                            },
                            onDismiss: {
                                withAnimation(BurinMotion.standard) {
                                    codeReviewService.dismissBanner()
                                }
                            }
                        )
                    }
                    .padding(.horizontal, WindowButtonSpace.width + BurinSpacing.md)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(BurinMotion.standard, value: codeReviewService.showReviewBanner)
            .overlay(alignment: .bottom) {
                if codeReviewService.isReviewing {
                    reviewProgressPill
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if pairReviewService.isReviewing {
                    pairReviewProgressPill
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(BurinMotion.standard, value: codeReviewService.isReviewing)
            .animation(BurinMotion.standard, value: pairReviewService.isReviewing)

            if showCommandPalette {
                Observing(conversation) { conversation in
                    ChoosingFile(selection: services.selection, isFromClosingField: true) { file in
                        CommandPaletteView(
                            isPresented: $showCommandPalette,
                            mode: $commandPaletteMode,
                            fileSystem: fileSystem,
                            selectedFilePath: file,
                            extensionCommands: extensionRegistry.commands,
                            agentManifests: conversation.availablePersonas,
                            onExtensionCommand: { cmd in
                                Task {
                                    let output = await extensionRegistry.runCommand(cmd, projectRoot: fileSystem.rootPath)
                                    if !output.isEmpty {
                                        NotificationManager.shared.addNotification(.info(output.prefix(200).description))
                                    }
                                }
                            },
                            onAgentManifest: { manifest in
                                if !conversation.entries.isEmpty {
                                    ChatHistoryService.shared.createConversation()
                                    conversation.clearConversation()
                                    conversation.currentRunRecordPath = nil
                                    conversation.taskState.clear()
                                }
                                conversation.invokePersona(manifest)
                            }
                        )
                    }
                }
            }

            if showSymbolSearch {
                ChoosingFile(selection: services.selection, isFromClosingField: true) {
                    SymbolSearchView(
                        isPresented: $showSymbolSearch,
                        selectedFilePath: $0
                    )
                }
            }

            if showLoadSkillPicker, let root = fileSystem.rootPath {
                LoadSkillPickerView(
                    isPresented: $showLoadSkillPicker,
                    projectRoot: root,
                    onSelect: handleLoadSkillSelection
                )
            }

            // Repo scanner progress overlay
            if fileSystem.rootPath != nil {
                ScanProgressOverlay(scanner: RepoScanner.shared)
            }

            // Enrichment progress overlay
            if isEnriching {
                enrichmentOverlay
            }

            // Developer performance HUD (RAM/CPU/LSP/parse-times/tokens).
            // Anchored to the top-trailing corner so it doesn't fight the
            // tab bar.
            performanceOverlayLayer

            if !showPerformanceOverlay {
                ambientAdvisorLayer
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .togglePerformanceOverlay)) { _ in
            setPerformanceOverlay(!showPerformanceOverlay)
        }
        .onReceive(NotificationCenter.default.publisher(for: .ambientAdvisorSettingsDidChange)) { _ in
            ambientAdvisor.clearDismissedTips()
            refreshAmbientAdvisor()
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorContentDidChange)) { _ in
            noteAmbientAdvisorUserActivity()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentTurnCompleted)) { _ in
            refreshAmbientAdvisor()
        }
        .onChange(in: diagnosticsManager, of: \.errorCount) { _ in
            refreshAmbientAdvisor()
        }
        .onChange(in: diagnosticsManager, of: \.warningCount) { _ in
            refreshAmbientAdvisor()
        }
        .onChange(of: enrichmentReadinessStatus) {
            refreshAmbientAdvisor()
        }
        .onChange(in: conversation.runtimeState, of: \.isProcessing) { _ in
            refreshAmbientAdvisor()
        }
        .onFileChange(in: services.selection) { _, _ in
            refreshAmbientAdvisor()
        }
        .onChange(of: showPerformanceOverlay) { _, newValue in
            if newValue {
                performanceMonitor.start()
            } else {
                performanceMonitor.stop()
            }
        }
        .onAppear {
            if showPerformanceOverlay {
                performanceMonitor.start()
            }
            refreshAmbientAdvisor()
        }
    }

    @ViewBuilder
    private var performanceOverlayLayer: some View {
        if showPerformanceOverlay {
            VStack {
                HStack {
                    Spacer()
                    PerformanceOverlayView(
                        monitor: performanceMonitor,
                        onClose: { setPerformanceOverlay(false) }
                    )
                    .padding(.top, 44)
                    .padding(.trailing, 12)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                Spacer()
            }
        }
    }

    private func setPerformanceOverlay(_ visible: Bool) {
        withAnimation(BurinMotion.standard) {
            showPerformanceOverlay = visible
        }
    }

    private var enrichmentOverlay: some View {
        VStack(spacing: 0) {
            Spacer()
            HStack(spacing: 12) {
                ProgressView()
                    .scaleEffect(0.7)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 4) {
                    Text(enrichmentPhase)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(BurinColors.info)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: BurinCornerRadius.lg)
                            .stroke(BurinColors.info.opacity(0.3), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            .padding(.horizontal, 24)
            .padding(.bottom, 48)
        }
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .animation(BurinMotion.standard, value: isEnriching)
    }

}

/// A toggle button for panel mode pickers (e.g. AI Chat / PRs) with hover feedback.
private struct PanelModeButton: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
            .foregroundColor(isSelected ? BurinColors.accent : .secondary)
        }
        .buttonStyle(BurinCompactButtonStyle(isSelected: isSelected))
        .accessibilityLabel(title)
    }
}
