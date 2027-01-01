//
//  EditorStatusBar.swift
//  burin
//
//  Status bar and navigation helpers for EditorView. The bar holds five
//  things: branch and changes, problems, caret, language, notifications.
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
            openToType(loc.filePath)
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
            openToType(loc.filePath)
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
        HStack(spacing: BurinSpacing.sm) {
            GitStatusView(
                gitService: gitService,
                onOpenGitSummary: { showGitCommit = true },
                onOpenProjectDiff: { showProjectDiff = true },
                onSwitchWorktree: switchToWorktree,
                onCreateWorktree: presentCreateWorktreeFlow,
                onManageWorktrees: presentManageWorktrees
            )

            ProblemsStatusButton(diagnostics: diagnosticsManager) {
                bottomPanelTab = .problems
                showTerminal = true
            }

            Spacer()

            FollowingFile(selection: services.selection) { path in
                if let path {
                    if let document = openDocuments[path] { CursorStatusButton(caret: caret, document: document) }
                    LanguageStatusItem(filePath: path, projectState: projectState, lspManager: lspManager)
                }
            }

            NotificationsStatusButton(
                manager: notificationManager,
                requestStore: harnSidebarStore,
                isPresented: $showNotifications,
                onOpenRequests: { openSidebar(.inbox) }
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        // Its own section: the sidebar sections' tint, set off from the panes
        // above by the same hairline the panes use between each other.
        .background(BurinColors.surfaceSubtle)
        .overlay(alignment: .top) { PanelBoundaryDivider() }
        .foregroundColor(colors.panelForeground.opacity(0.7))
        .reportsWorkbenchChrome(.statusBar)
    }
}

/// Error and warning counts; opens the Problems panel. Hidden when clean.
struct ProblemsStatusButton: View {
    @ObservedObject var diagnostics: DiagnosticsManager
    let onOpen: () -> Void

    var body: some View {
        if diagnostics.errorCount > 0 || diagnostics.warningCount > 0 {
            let summary = L10n.ProblemPanelExt.problemSummary(
                errors: diagnostics.errorCount,
                warnings: diagnostics.warningCount
            )
            Button(action: onOpen) {
                HStack(spacing: 6) {
                    if diagnostics.errorCount > 0 {
                        count(diagnostics.errorCount, icon: "xmark.circle.fill", color: BurinColors.danger)
                    }
                    if diagnostics.warningCount > 0 {
                        count(diagnostics.warningCount, icon: "exclamationmark.triangle.fill", color: BurinColors.warning)
                    }
                }
            }
            .burinControl(.compact)
            .help(summary)
            .accessibilityLabel(summary)
        }
    }

    private func count(_ value: Int, icon: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).foregroundColor(color)
            Text("\(value)")
        }
        .font(.burin(BurinFontSize.label))
    }
}

/// Caret position; opens Go to Line. Line count and indentation are in the tooltip.
struct CursorStatusButton: View {
    @ObservedObject var caret: EditorCaret
    @ObservedObject var document: DocumentModel

    var body: some View {
        Button {
            NotificationCenter.default.post(name: .goToLine, object: nil)
        } label: {
            Text(L10n.StatusBar.cursorPosition(line: caret.line, col: caret.column))
                .font(.burin(BurinFontSize.label))
                .monospacedDigit()
        }
        .burinControl(.compact)
        .help(fileSummary)
    }

    private var fileSummary: String {
        let content = document.content
        let lines = NativeEditorSelectionEngine.lineStarts(in: content as NSString).count
        let formatter = FormatterService.shared
        let (usesSpaces, size) = formatter.autoDetectIndentation
            ? formatter.detectIndentation(in: content, fallbackTabSize: formatter.tabSize)
            : (formatter.useSpacesForTabs, formatter.tabSize)
        return "\(L10n.StatusBar.lineCount(lines)), \(usesSpaces ? "Spaces: \(size)" : "Tabs")"
    }
}

/// What the language dot says. A stopped helper server counts, because its
/// checks silently stop with it.
enum LanguageServerState: Equatable {
    case none
    case running(String)
    case stopped(String)

    static let ruleEngineID = "harn-rule-engine"

    static func resolve(languageId: String, servers: [String: Bool]) -> LanguageServerState {
        let own = serverIDs(for: languageId).first { servers[$0] != nil }
        if let own, servers[own] == false { return .stopped(displayName(own)) }
        if servers[ruleEngineID] == false { return .stopped(displayName(ruleEngineID)) }
        return own.map { .running(displayName($0)) } ?? .none
    }

    /// Server configurations name a few languages differently from the editor.
    private static func serverIDs(for languageId: String) -> [String] {
        switch languageId {
        case "javascript": ["typescript", "javascript"]
        case "shell": ["bash"]
        default: [languageId]
        }
    }

    private static func displayName(_ id: String) -> String {
        if id == ruleEngineID { return "Code rules" }
        return LanguageRegistry.shared.language(forExtension: id)?.displayName ?? id.capitalized
    }

    var help: String? {
        switch self {
        case .none: nil
        case .running(let name): L10n.StatusBar.lspRunning(name)
        case .stopped(let name): L10n.StatusBar.lspStopped(name)
        }
    }

    var color: Color? {
        switch self {
        case .none: nil
        case .running: BurinColors.success
        case .stopped: BurinColors.danger
        }
    }
}

/// The file's language, with its server's state as a dot.
struct LanguageStatusItem: View {
    let filePath: String
    @ObservedObject var projectState: ProjectStateManager
    @ObservedObject var lspManager: LSPManager

    var body: some View {
        let state = LanguageServerState.resolve(
            languageId: projectState.effectiveLanguageId(forPath: filePath),
            servers: lspManager.activeServers
        )
        HStack(spacing: 0) {
            if let color = state.color, let help = state.help {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .help(help)
                    .accessibilityElement()
                    .accessibilityLabel(help)
            }
            LanguagePickerButton(filePath: filePath, projectState: projectState)
        }
    }
}

/// The bell. Requests waiting on the person count here too, because an agent
/// is blocked until they are answered.
struct NotificationsStatusButton: View {
    @ObservedObject var manager: NotificationManager
    @ObservedObject var requestStore: HarnOrchestratorSidebarStore
    @Binding var isPresented: Bool
    let onOpenRequests: () -> Void

    var body: some View {
        let requests = requestStore.hitlRequests.count
        let badge = manager.unreadCount + requests
        Button(action: { isPresented.toggle() }, label: {
            Image(systemName: manager.hasErrors ? "bell.badge.fill" : "bell.fill")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(manager.hasErrors ? BurinColors.danger : BurinColors.textMuted)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(L10n.PendingRequests.badge(badge))
                            .font(.burin(BurinFontSize.micro, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(BurinColors.accent)
                            .continuousCornerRadius(BurinCornerRadius.md)
                            .fixedSize()
                            .offset(x: 6, y: -4)
                    }
                }
        })
        .buttonStyle(PlainButtonStyle())
        .plainButtonHover()
        .help(requests > 0
            ? L10n.PendingRequests.label(requests)
            : L10n.StatusBarExt.notificationsHelp(manager.unreadCount))
        .accessibilityLabel(L10n.StatusBarExt.notifications(manager.unreadCount))
        .accessibilityValue(requests > 0 ? L10n.PendingRequests.label(requests) : "")
        .accessibilityHint(L10n.StatusBarExt.notificationsHint)
        .popover(isPresented: $isPresented) {
            VStack(spacing: 0) {
                if requests > 0 {
                    Button {
                        isPresented = false
                        onOpenRequests()
                    } label: {
                        Label(L10n.PendingRequests.label(requests), systemImage: "person.badge.key")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.burinPrimary)
                    .padding(BurinSpacing.sm)
                    Divider()
                }
                NotificationCenterView(manager: manager)
            }
            .frame(width: 360, height: 400)
        }
    }
}

/// Keeps navigation-history publications scoped to the two controls that read
/// them, at the start of the breadcrumb bar. EditorView owns the reference without observing its change publisher.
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
