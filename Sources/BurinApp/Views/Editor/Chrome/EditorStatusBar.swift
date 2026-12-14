//
//  EditorStatusBar.swift
//  burin
//
//  Status bar rendering and navigation helpers for EditorView.
//

import SwiftUI
import AppKit
import BurinCore

extension EditorView {
    func revealProjectRootInFinder() {
        guard let root = fileSystem.rootPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root)])
    }

    func navigateBack() {
        if let loc = navigationHistory.goBack() {
            suppressSelectionHistoryTracking = true
            selectedFilePath = loc.filePath
            if let line = loc.line {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NotificationCenter.default.post(
                        name: .editorScrollToLine,
                        object: nil,
                        userInfo: ["line": line, "filePath": loc.filePath]
                    )
                }
            }
        }
    }

    func navigateForward() {
        if let loc = navigationHistory.goForward() {
            suppressSelectionHistoryTracking = true
            selectedFilePath = loc.filePath
            if let line = loc.line {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NotificationCenter.default.post(
                        name: .editorScrollToLine,
                        object: nil,
                        userInfo: ["line": line, "filePath": loc.filePath]
                    )
                }
            }
        }
    }

    var statusBar: some View {
        HStack(spacing: 12) {
            // Back / Forward navigation
            NavigationHistoryControls(
                history: navigationHistory,
                onNavigateBack: navigateBack,
                onNavigateForward: navigateForward
            )

            Button(action: revealProjectRootInFinder) {
                Text(fileSystem.projectName)
                    .font(.burin(BurinFontSize.body))
            }
            .burinControl(.compact)
            .help(L10n.StatusBarExt.revealProjectRoot)
            .accessibilityLabel(L10n.StatusBarExt.projectRoot(fileSystem.projectName))
            .accessibilityHint(L10n.StatusBarExt.revealProjectRootHint)

            GitStatusView(
                gitService: gitService,
                onOpenGitSummary: { showGitCommit = true },
                onOpenProjectDiff: { showProjectDiff = true },
                onSwitchWorktree: switchToWorktree,
                onCreateWorktree: presentCreateWorktreeFlow,
                onManageWorktrees: presentManageWorktrees
            )

            // Diagnostics summary
            if diagnosticsManager.errorCount > 0 || diagnosticsManager.warningCount > 0 {
                HStack(spacing: 6) {
                    if diagnosticsManager.errorCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.red)
                            Text("\(diagnosticsManager.errorCount)")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.red)
                        }
                    }
                    if diagnosticsManager.warningCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.orange)
                            Text("\(diagnosticsManager.warningCount)")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.orange)
                        }
                    }
                }
            }

            // Repo scanner status
            ScanStatusBadge(scanner: RepoScanner.shared)

            if !conversation.taskState.tasks.isEmpty {
                Button(action: { projectSidebarTab = .tasks }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: conversation.taskState.activeTaskCount > 0 ? "checklist.checked" : "checklist")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(conversation.taskState.terminalFailureCount > 0 ? .red : .orange)
                        Text(backgroundTaskStatusText)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.gray)
                    }
                })
                .burinControl(.compact)
                .help("Open the background task panel")
                .accessibilityLabel("Open background tasks")
                .accessibilityHint("Shows delegated worker activity, task timelines, and results")
            }

            if enrichmentReadinessStatus.isVisible && !isEnriching {
                Button(action: { activeEditorAlert = .enrichment }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: enrichmentReadinessStatus.systemImageName)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(
                                enrichmentReadinessStatus == .incomplete
                                    ? .orange
                                    : BurinColors.info
                            )
                        Text(enrichmentReadinessStatus.title)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.primary)
                    }
                })
                .burinControl(.compact)
                .help(enrichmentReadinessStatus.help)
                .accessibilityLabel(enrichmentReadinessStatus.accessibilityLabel)
                .accessibilityHint(enrichmentReadinessStatus.accessibilityHint)
            }

            // Recovery copies are separate from saving the original files.
            if autoSaveService.isEnabled {
                Button(action: {
                    settingsDestination = .setting(SettingsRegistry.recoveryCopies)
                    showSettings = true
                }, label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                        Text(L10n.StatusBar.recovery)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                })
                .burinControl(.compact)
                .help(L10n.StatusBarExt.recoveryCopiesSettingsHint)
                .accessibilityLabel(L10n.StatusBar.recoveryCopiesEnabled)
                .accessibilityHint(L10n.StatusBarExt.recoveryCopiesSettingsHint)
            }

            // External agent connections. The idle "ready" state is not
            // actionable, so the pill only appears once an agent connects;
            // the session notebook stays reachable from the command palette.
            if acpBridge.isRunning && acpBridge.connectedAgents > 0 {
                Button(action: {
                    showHarnNotebook = true
                    Task { await harnNotebookRunner.configure(from: conversation) }
                }, label: {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(acpBridge.connectedAgents > 0 ? Color.green : Color.gray)
                            .frame(width: 6, height: 6)
                        Text(acpBridge.statusText)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.gray)
                    }
                })
                .burinControl(.compact)
                .help(L10n.StatusBarExt.acpNotebook)
                .accessibilityLabel(L10n.StatusBarExt.acpNotebook)
                .accessibilityHint(L10n.StatusBarExt.acpNotebookHint)
            }

            Spacer()

            // Compact model indicator (visible when LLM sidebar is collapsed)
            if !showLLMPanel {
                let providerReady: Bool = {
                    switch modelRegistry.selectedModel.provider {
                    case .anthropic: return secrets.hasAnthropicKey
                    case .openai: return secrets.hasOpenAIKey
                    case .openrouter: return secrets.hasOpenRouterKey
                    case .vercelAIGateway: return secrets.hasVercelAIGatewayKey
                    case .huggingface: return secrets.hasHuggingFaceKey
                    case .together: return secrets.hasTogetherAIKey
                    case .ollama: return true
                    case .local: return LocalLLMSettings.isConfigured()
                    case .llamacpp: return true
                    case .dashscope: return secrets.hasDashScopeKey
                    case .fireworks: return secrets.hasFireworksKey
                    case .mlx: return true
                    case .moonshot: return secrets.hasMoonshotKey
                    case .deepinfra: return secrets.hasDeepInfraKey
                    case .sambanova: return secrets.hasSambaNovaKey
                    case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
                         .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
                        return ModelProviderStatus.hasCatalogCredential(
                            for: modelRegistry.selectedModel.provider
                        )
                    }
                }()
                                Button(action: { showLLMPanel = true }, label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(providerReady ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Image(systemName: modelRegistry.selectedModel.provider.iconName)
                            .font(.burin(BurinFontSize.caption))
                        Text(modelRegistry.selectedModel.name)
                            .font(.burin(BurinFontSize.label))
                    }
                    .foregroundColor(.secondary)
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .help(L10n.StatusBarExt.currentModelHelp(modelRegistry.selectedModel.name))
                .accessibilityLabel(L10n.StatusBarExt.currentModel(modelRegistry.selectedModel.name))
                .accessibilityHint(L10n.StatusBarExt.openAIPanelHint)
            }

            // Cursor position and file stats
            if let path = selectedFilePath, let doc = openDocuments[path] {
                let lineCount = NativeEditorSelectionEngine.lineStarts(in: doc.content as NSString).count
                let formatter = FormatterService.shared
                let (detectedSpaces, detectedSize) = formatter.detectIndentation(in: doc.content, fallbackTabSize: formatter.tabSize)
                let indentLabel = formatter.autoDetectIndentation
                    ? (detectedSpaces ? "Spaces: \(detectedSize)" : "Tabs")
                    : (formatter.useSpacesForTabs ? "Spaces: \(formatter.tabSize)" : "Tabs")

                HStack(spacing: 4) {
                    Text(L10n.StatusBar.cursorPosition(line: cursorLine, col: cursorColumn))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                        .statusSegment()
                    Text(L10n.StatusBar.lineCount(lineCount))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                        .statusSegment()
                    Text(indentLabel)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                        .statusSegment()
                }
            }

            // Language tooling status. Internal helper servers (the rule
            // engine) only surface when something is wrong; language servers
            // get a readable name instead of a raw server id.
            ForEach(Array(lspManager.activeServers.keys.sorted()), id: \.self) { lang in
                let isActive = lspManager.activeServers[lang] == true
                if !(isActive && Self.isInternalLanguageServer(lang)) {
                    let label = Self.languageServerDisplayName(lang)
                    HStack(spacing: 3) {
                        Circle()
                            .fill(isActive ? Color.green : Color.red)
                            .frame(width: 6, height: 6)
                        Text(label)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.gray)
                    }
                    .help(isActive ? L10n.StatusBar.lspRunning(label) : L10n.StatusBar.lspStopped(label))
                }
            }

            // Pending edits indicator — opens the unified review surface.
            if pendingEditsManager.hasPendingEdits {
                Button(action: { NotificationCenter.default.post(name: .openAgentReview, object: nil) }, label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pencil.circle.fill")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(BurinColors.accent)
                        Text("\(pendingEditsManager.pendingCount)")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(BurinColors.accent)
                    }
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .help(L10n.StatusBar.pendingEdits)
                .accessibilityLabel(L10n.StatusBar.pendingEdits)
                .accessibilityHint(L10n.StatusBarExt.pendingEditsHint)
            }

            // Notifications bell
            if !harnSidebarStore.hitlRequests.isEmpty {
                Button(action: { showHitlInbox.toggle() }, label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "person.badge.key")
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(BurinColors.accent)

                        Text(L10n.PendingRequests.badge(harnSidebarStore.hitlRequests.count))
                            .font(.burin(BurinFontSize.micro, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(BurinColors.accent)
                            .continuousCornerRadius(BurinCornerRadius.md)
                            .offset(x: 6, y: -4)
                    }
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .help(L10n.PendingRequests.label(harnSidebarStore.hitlRequests.count))
                .accessibilityLabel(L10n.PendingRequests.label(harnSidebarStore.hitlRequests.count))
                .accessibilityHint("Open requests")
                .popover(isPresented: $showHitlInbox) {
                    HitlInboxView(
                        requests: harnSidebarStore.hitlRequests,
                        respondingIDs: harnSidebarStore.respondingHitlRequestIDs,
                        onSubmit: { request, action in
                            Task { await harnSidebarStore.submitHitlResponse(request: request, action: action) }
                        }
                    )
                    .frame(width: 420, height: 420)
                }
            }

            Button(action: { showNotifications.toggle() }, label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: notificationManager.hasErrors ? "bell.badge.fill" : "bell.fill")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(notificationManager.hasErrors ? .red : .gray)

                    if notificationManager.unreadCount > 0 {
                        Text("\(min(notificationManager.unreadCount, 99))")
                            .font(.burin(BurinFontSize.micro, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(BurinColors.accent)
                            .continuousCornerRadius(BurinCornerRadius.md)
                            .offset(x: 6, y: -4)
                    }
                }
            })
            .buttonStyle(PlainButtonStyle())
            .plainButtonHover()
            .help(L10n.StatusBarExt.notificationsHelp(notificationManager.unreadCount))
            .accessibilityLabel(L10n.StatusBarExt.notifications(notificationManager.unreadCount))
            .accessibilityHint(L10n.StatusBarExt.notificationsHint)
            .popover(isPresented: $showNotifications) {
                NotificationCenterView(manager: notificationManager)
                    .frame(width: 360, height: 400)
            }

            if let path = selectedFilePath {
                LanguagePickerButton(
                    filePath: path,
                    projectState: projectState
                )
            }

                        Button(action: { showAbout = true }, label: {
                Text(L10n.StatusBar.appName)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .tracking(2)
                    .foregroundColor(BurinColors.accent.opacity(0.7))
            })
            .buttonStyle(PlainButtonStyle())
            .plainButtonHover()
            .help(L10n.StatusBar.about)
            .accessibilityLabel(L10n.StatusBar.about)
            .accessibilityHint(L10n.StatusBarExt.aboutHint)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // Its own section: the sidebar sections' tint, set off from the panes
        // above by the same hairline the panes use between each other.
        .background(BurinColors.surfaceSubtle)
        .overlay(alignment: .top) { PanelBoundaryDivider() }
        .foregroundColor(colors.panelForeground.opacity(0.7))
        .reportsWorkbenchChrome(.statusBar)
    }

    /// Helper servers that users never configure directly; healthy ones are
    /// noise in the status bar, so they only show in their failure state.
    static func isInternalLanguageServer(_ id: String) -> Bool {
        id == "harn-rule-engine"
    }

    static func languageServerDisplayName(_ id: String) -> String {
        id == "harn-rule-engine" ? "Code rules" : id.uppercased()
    }

    private var backgroundTaskStatusText: String {
        if conversation.taskState.activeTaskCount > 0 {
            return "\(conversation.taskState.activeTaskCount) task\(conversation.taskState.activeTaskCount == 1 ? "" : "s")"
        }
        if conversation.taskState.terminalFailureCount > 0 {
            return "\(conversation.taskState.terminalFailureCount) need attention"
        }
        return "\(conversation.taskState.tasks.count) task\(conversation.taskState.tasks.count == 1 ? "" : "s")"
    }
}

/// Keeps navigation-history publications scoped to the two controls that read
/// them. EditorView owns the reference without observing its change publisher.
struct NavigationHistoryControls: View {
    @ObservedObject var history: NavigationHistory
    let onNavigateBack: () -> Void
    let onNavigateForward: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            BurinIconButton(title: L10n.StatusBar.goBack, systemImage: "chevron.left",
                            help: L10n.StatusBarExt.previousLocationHint, action: onNavigateBack)
            .disabled(!history.canGoBack)
            .accessibilityIdentifier("NavigationHistory.back")

            BurinIconButton(title: L10n.StatusBar.goForward, systemImage: "chevron.right",
                            help: L10n.StatusBarExt.nextLocationHint, action: onNavigateForward)
            .disabled(!history.canGoForward)
            .accessibilityIdentifier("NavigationHistory.forward")
        }
    }
}
