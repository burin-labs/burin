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
    private var splitEditorWithNavigation: some View {
        SplitEditorView(
            splitState: splitState,
            themeManager: themeManager,
            openDocuments: openDocuments,
            activeFilePath: selectedFilePath,
            onNavigate: { navPath, navLine in
                DispatchQueue.main.async {
                    if let current = selectedFilePath {
                        navigationHistory.push(NavigationLocation(filePath: current, line: cursorLine))
                    }
                    selectedFilePath = navPath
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

    /// The width each open side pane asks for; `WorkbenchColumnLayout`
    /// decides what it actually gets.
    private var requestedColumnWidths: [WorkbenchColumnLayout.Pane: CGFloat] {
        var requested: [WorkbenchColumnLayout.Pane: CGFloat] = [:]
        if fileSystem.rootPath != nil { requested[.fileTree] = fileTreeWidth }
        if showLLMPanel { requested[.agent] = llmPanelWidth }
        if showDebugSidebar { requested[.debugSidebar] = 280 }
        if showSessionPane { requested[.sessions] = sessionPaneWidth }
        return requested
    }

    @ViewBuilder
    private func fileTreePanel(width: CGFloat) -> some View {
        ProjectSidebarView(
            fileSystem: fileSystem,
            selectedFilePath: $selectedFilePath,
            highlightedDirectoryPath: $highlightedDirectoryPath,
            orchestratorStore: harnSidebarStore,
            proposalStore: workflowProposalStore,
            taskStore: conversation.taskState,
            crystallizationStore: crystallizationInboxStore,
            sliceService: sliceService,
            selectedTab: $projectSidebarTab
        )
            .frame(width: width)
            .background(colors.panelBackground)
    }

    @ViewBuilder
    private var fileTreeDivider: some View {
        DraggableDivider(
            size: $fileTreeWidth,
            direction: .vertical,
            minSize: WorkbenchColumnLayout.Pane.fileTree.minimumWidth,
            maxSize: 720,
            inverted: !fileTreeOnLeft
        )
    }

    @ViewBuilder
    private func llmPanel(width: CGFloat) -> some View {
        DraggableDivider(
            size: $llmPanelWidth,
            direction: .vertical,
            minSize: WorkbenchColumnLayout.Pane.agent.minimumWidth,
            maxSize: 800,
            inverted: llmPanelOnRight
        )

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
                .background(Color.gray.opacity(0.06))
                Divider()
            }

            if showPRPanel {
                prPanelContent
            } else if dispatcherModeEnabled {
                DispatcherView(
                    conversation: conversation,
                    harnSidebarStore: harnSidebarStore,
                    openHitlInbox: { projectSidebarTab = .hitl },
                    openWorkflowInbox: { projectSidebarTab = .inbox },
                    onCreateTaskFromChat: { request in
                        createHomeTaskFromChat(request)
                    }
                )
            } else {
                LLMPanelView(
                    conversation: conversation,
                    harnSidebarStore: harnSidebarStore,
                    openHitlInbox: { projectSidebarTab = .hitl },
                    openWorkflowInbox: { projectSidebarTab = .inbox },
                    onCreateTaskFromChat: { request in
                        createHomeTaskFromChat(request)
                    }
                )
            }
        }
        .frame(width: width)
        .background(colors.panelBackground)
        .accessibilityIdentifier("burin.llmPanel")
    }

    var mainContent: some View {
        ZStack {
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    let columns = WorkbenchColumnLayout.resolve(
                        containerWidth: geometry.size.width,
                        requested: requestedColumnWidths
                    )
                    HStack(alignment: .top, spacing: 0) {
                        // Left side panels
                        if fileTreeOnLeft, let width = columns.width(of: .fileTree) {
                            fileTreePanel(width: width)
                            fileTreeDivider
                        }
                        if !llmPanelOnRight, let width = columns.width(of: .agent) {
                            llmPanel(width: width)
                        }

                        // Center: Tabs + Editor + Terminal
                        HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            tabBar
                            PanelBoundaryDivider()

                            if showProjectSearch, let root = fileSystem.rootPath {
                                ProjectSearchView(
                                    isPresented: $showProjectSearch,
                                    selectedFilePath: $selectedFilePath,
                                    projectRoot: root,
                                    onEditAll: { results, query in
                                        if let doc = MultibufferService.shared.createFromSearchResults(results, query: query) {
                                            openMultibuffers.append(doc)
                                            activeMultibufferId = doc.id
                                            selectedFilePath = nil
                                            isHomeTabActive = false
                                            showProjectSearch = false
                                        }
                                    }
                                )
                                Divider()
                            }

                            // Breadcrumbs
                            if let path = selectedFilePath {
                                HStack(spacing: 0) {
                                    BreadcrumbsView(
                                        projectName: fileSystem.projectName,
                                        filePath: path,
                                        projectRoot: fileSystem.rootPath ?? "",
                                        currentScope: currentScope,
                                        onSegmentTap: { segment in
                                            handleBreadcrumbTap(segment, currentFilePath: path)
                                        },
                                        onSiblingSelected: { siblingPath in
                                            handleBreadcrumbSiblingSelected(siblingPath)
                                        }
                                    )
                                    Spacer()

                                    // Split controls
                                    HStack(spacing: 4) {
                                        BurinIconButton(title: L10n.Accessibility.splitEditorRight,
                                                        systemImage: "rectangle.split.1x2",
                                                        help: L10n.SplitEditor.splitRightHint) {
                                            splitState.split(direction: .horizontal)
                                        }

                                        BurinIconButton(title: L10n.Accessibility.splitEditorDown,
                                                        systemImage: "rectangle.split.2x1",
                                                        help: L10n.SplitEditor.splitDownHint) {
                                            splitState.split(direction: .vertical)
                                        }
                                    }
                                    .padding(.trailing, 4)

                                    // Preview toggle: built-in markdown, or any
                                    // extension `editor.preview` matching this file.
                                    if isMarkdownFile(path) || extensionRegistry.previewer(forFile: path) != nil {
                                        BurinIconButton(title: L10n.Accessibility.toggleMarkdownPreview,
                                                        systemImage: showMarkdownPreview ? "eye.fill" : "eye",
                                                        help: "Switch between source and the rendered preview",
                                                        tint: showMarkdownPreview ? BurinColors.accent : .secondary) {
                                            showMarkdownPreview.toggle()
                                        }
                                        .padding(.trailing, 8)
                                    }
                                }
                            }

                            if let path = selectedFilePath, let doc = openDocuments[path] {
                                // Pending AI edits banner
                                PendingEditsBanner(
                                    filePath: path,
                                    editsManager: pendingEditsManager
                                )

                                // Conflict resolution banner
                                if doc.conflict != nil {
                                    FileConflictBanner(document: doc, themeManager: themeManager)
                                }

                                // Deleted on disk warning
                                if doc.isDeletedOnDisk {
                                    HStack(spacing: 6) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundColor(.orange)
                                        Text(L10n.Editor.deletedOnDisk)
                                            .font(.burin(BurinFontSize.body))
                                        Spacer()
                                        Button(L10n.Common.save) { Task { await saveDocument(at: path) } }
                                            .font(.burin(BurinFontSize.body, weight: .medium))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.orange.opacity(0.1))
                                }

                                if doc.hasMergeConflictMarkers {
                                    // Merge conflict editor replaces normal editor
                                    MergeConflictEditorView(
                                        session: mergeConflictSession(for: path, content: doc.content),
                                        themeManager: themeManager
                                    )
                                    .onReceive(NotificationCenter.default.publisher(for: .mergeConflictResolved)) { notification in
                                        guard let info = notification.userInfo,
                                              let resolvedPath = info["filePath"] else { return }
                                        if let resolvedPath = resolvedPath as? String,
                                           let resolvedContent = info["content"] as? String,
                                           resolvedPath == path {
                                            doc.content = resolvedContent
                                            mergeConflictSessions.removeValue(forKey: path)
                                            Task { await saveDocument(at: path) }
                                        }
                                    }
                                } else if isMarkdownFile(path) && showMarkdownPreview {
                                    // Split view: editor + built-in markdown preview
                                    HSplitView {
                                        splitEditorWithNavigation
                                            .background(colors.editorBackground)

                                        MarkdownPreviewView(
                                            content: doc.content,
                                            themeColors: colors
                                        )
                                        .frame(minWidth: 200)
                                    }
                                } else if showMarkdownPreview,
                                          let preview = extensionRegistry.previewer(forFile: path) {
                                    // Split view: editor + extension-contributed preview
                                    HSplitView {
                                        splitEditorWithNavigation
                                            .background(colors.editorBackground)

                                        ContributionPreviewPane(
                                            installed: preview.installed,
                                            contribution: preview.contribution,
                                            filePath: path,
                                            content: doc.content
                                        )
                                        .frame(minWidth: 200)
                                    }
                                } else {
                                    splitEditorWithNavigation
                                        .background(colors.editorBackground)
                                }
                            } else if let mbId = activeMultibufferId,
                                      let mbDoc = openMultibuffers.first(where: { $0.id == mbId }) {
                                MultibufferView(
                                    document: mbDoc,
                                    colors: colors,
                                    onOpenFile: { path, _ in
                                        activeMultibufferId = nil
                                        isHomeTabActive = false
                                        openFile(at: path)
                                        selectedFilePath = path
                                    }
                                )
                            } else if let cid = activeCanvasId,
                                      let canvas = openCanvases.first(where: { $0.canvasId == cid }) {
                                CanvasContainerView(
                                    viewModel: canvas,
                                    themeManager: themeManager,
                                    onClose: {
                                        activeCanvasId = nil
                                    },
                                    onOpenFile: { path in
                                        activeCanvasId = nil
                                        isHomeTabActive = false
                                        openFile(at: path)
                                        selectedFilePath = path
                                    },
                                    onAskAgent: { comment in
                                        askAgent(from: comment, on: canvas)
                                    }
                                )
                            } else if isHomeTabOpen && isHomeTabActive {
                                DashboardHomeView(
                                    viewModel: dashboardHomeViewModel,
                                    projectRoot: fileSystem.rootPath,
                                    onOpenTaskCanvas: { sectionID, card in
                                        openTaskCanvas(sectionID: sectionID, cardID: card.id)
                                    }
                                )
                            } else {
                                emptyState
                            }

                            if showDebugBar {
                                DebugBarView(
                                    debugManager: debugManager,
                                    showSessionPane: $showSessionPane,
                                    isSessionPaneVisible: columns.width(of: .sessions) != nil,
                                    onPlay: { triggerDebugForActiveFile() },
                                    onRerun: { rerunLastDebug() },
                                    canPlay: isActiveFileDebuggable
                                )
                                .sheet(isPresented: $showDebugPromptSheet) {
                                    DebugTaskPromptSheet(
                                        lastPrompt: debugManager.lastDebugPrompt.isEmpty
                                            ? nil
                                            : debugManager.lastDebugPrompt,
                                        onRun: { prompt in
                                            showDebugPromptSheet = false
                                            launchHarnDebug(task: prompt)
                                        },
                                        onUseChat: {
                                            showDebugPromptSheet = false
                                            handDebugPromptToChat()
                                        },
                                        onCancel: { showDebugPromptSheet = false }
                                    )
                                }
                                .sheet(item: $pendingInstallConfig) { config in
                                    DebugAdapterInstallSheet(
                                        config: config,
                                        host: .current,
                                        onFinished: { onAdapterInstallFinished($0) }
                                    )
                                }
                                .sheet(item: $pendingLaunchEditorConfig) { config in
                                    let activePath = selectedFilePath ?? ""
                                    let root = ProjectStateManager.shared.projectRoot
                                        ?? URL(fileURLWithPath: activePath)
                                            .deletingLastPathComponent().path
                                    DebugLaunchConfigEditor(
                                        config: config,
                                        initialProgram: activePath,
                                        initialCwd: root,
                                        onLaunch: { program, args, cwd, extra in
                                            pendingLaunchEditorConfig = nil
                                            launchForLanguage(
                                                config: config,
                                                program: program,
                                                args: args,
                                                extra: extra,
                                                cwdOverride: cwd
                                            )
                                        },
                                        onCancel: { pendingLaunchEditorConfig = nil }
                                    )
                                }
                            }

                            if showTerminal {
                                DraggableDivider(
                                    size: $terminalHeight,
                                    direction: .horizontal,
                                    minSize: 60,
                                    maxSize: 500,
                                    inverted: true
                                )

                                VStack(spacing: 0) {
                                    // Bottom panel tab bar
                                    HStack(spacing: 0) {
                                        bottomPanelTabButton(L10n.BottomPanel.terminal, tab: .terminal, icon: "terminal")
                                        bottomPanelTabButton(
                                            L10n.BottomPanel.problems,
                                            tab: .problems,
                                            icon: "exclamationmark.triangle",
                                            badge: diagnosticsManager.errorCount + diagnosticsManager.warningCount
                                        )
                                        bottomPanelTabButton(
                                            L10n.BottomPanel.output,
                                            tab: .output,
                                            icon: "text.alignleft"
                                        )
                                        Spacer()
                                    }
                                    .frame(height: 24)
                                    .background(colors.panelBackground.opacity(0.6))

                                    Divider()

                                    // Panel content
                                    Group {
                                        switch bottomPanelTab {
                                        case .terminal:
                                            TerminalPaneView(
                                                projectRoot: fileSystem.rootPath,
                                                tabManager: terminalTabManager
                                            )
                                        case .problems:
                                            ProblemPanelView(diagnosticsManager: diagnosticsManager, selectedFilePath: $selectedFilePath)
                                        case .output:
                                            HarnLogsView()
                                        }
                                    }
                                }
                                // A short window keeps room for the editor above.
                                .frame(height: min(terminalHeight, geometry.size.height / 2))
                                .background(colors.panelBackground)
                            }
                        }
                        } // HStack for pair programming sidebar + editor
                        .frame(width: columns.centerWidth)
                        .background(colors.editorBackground)

                        // Right side panels
                        if !fileTreeOnLeft, let width = columns.width(of: .fileTree) {
                            fileTreeDivider
                            fileTreePanel(width: width)
                        }
                        if llmPanelOnRight, let width = columns.width(of: .agent) {
                            llmPanel(width: width)
                        }

                        if let width = columns.width(of: .debugSidebar) {
                            PanelBoundaryDivider()
                            DebugSidebarView(
                                debugManager: debugManager,
                                selectedFilePath: $selectedFilePath
                            )
                            .frame(width: width)
                            .background(colors.panelBackground)
                        }

                        if let width = columns.width(of: .sessions) {
                            PanelBoundaryDivider()
                            AgentSessionsPane()
                                .frame(width: width)
                                .background(colors.panelBackground)
                        }
                    }
                    // Top-anchored: if a column is ever taller than the window,
                    // the overflow is cut at the bottom and every pane header
                    // stays on screen instead of sliding under the title bar.
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                    .clipped()
                }

                statusBar
            }
            .frame(
                minWidth: MainWindowFramePolicy.minimumContentSize.width,
                minHeight: MainWindowFramePolicy.minimumContentSize.height
            )
            .overlay(alignment: .top) {
                if codeReviewService.showReviewBanner {
                    CodeReviewBannerView(
                        branchName: gitService.currentBranch,
                        onReview: {
                            codeReviewService.startReview(gitService: gitService)
                        },
                        onDismiss: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                codeReviewService.dismissBanner()
                            }
                        }
                    )
                    .padding(.horizontal, 40)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: codeReviewService.showReviewBanner)
            .overlay(alignment: .bottom) {
                if codeReviewService.isReviewing {
                    reviewProgressPill
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if pairReviewService.isReviewing {
                    pairReviewProgressPill
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: codeReviewService.isReviewing)
            .animation(.easeInOut(duration: 0.3), value: pairReviewService.isReviewing)

            if showCommandPalette {
                CommandPaletteView(
                    isPresented: $showCommandPalette,
                    mode: $commandPaletteMode,
                    fileSystem: fileSystem,
                    selectedFilePath: $selectedFilePath,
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

            if showSymbolSearch {
                SymbolSearchView(
                    isPresented: $showSymbolSearch,
                    selectedFilePath: $selectedFilePath
                )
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
        .onChange(of: diagnosticsManager.errorCount) {
            refreshAmbientAdvisor()
        }
        .onChange(of: diagnosticsManager.warningCount) {
            refreshAmbientAdvisor()
        }
        .onChange(of: enrichmentReadinessStatus) {
            refreshAmbientAdvisor()
        }
        .onChange(of: conversation.runtimeState.isProcessing) {
            refreshAmbientAdvisor()
        }
        .onChange(of: selectedFilePath) {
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
        withAnimation(.easeInOut(duration: 0.2)) {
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
                RoundedRectangle(cornerRadius: 8)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(BurinColors.info.opacity(0.3), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            .padding(.horizontal, 24)
            .padding(.bottom, 48)
        }
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .animation(.easeInOut(duration: 0.3), value: isEnriching)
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
