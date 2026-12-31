//
//  burinApp.swift
//  burin
//
//

import SwiftUI
import AppKit
import CoreSpotlight
import Darwin
import UserNotifications
import BurinCore
import LSPClient

@main
struct BurinCodeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var recentProjects = RecentProjectsManager.shared
    @StateObject private var transcriptDensity = TranscriptDensityStore.shared
    @ObservedObject private var appUpdater = NativeAppUpdater.shared
    private let launchOptions = FirstRunLaunchOptions.current

    var body: some Scene {
        // `String?.self` (vs `String.self`) makes the binding optional, which
        // lets SwiftUI auto-open a default window at launch without needing
        // an explicit openWindow(value:) call. Non-optional value-typed
        // WindowGroups don't materialize a window on cold-start since
        // macOS 14 — they wait for state restoration or an explicit open.
        // After `pkill -KILL` (no graceful save), restoration silently no-ops
        // and the app sits in its run loop with no window or Dock icon.
        WindowGroup(for: String?.self) { $projectPath in
            EditorView(initialProjectPath: projectPath ?? nil, launchOptions: launchOptions)
                // (`projectPath ?? nil` is intentional — the binding is
                // `String??`, the outer optional comes from the binding
                // itself, the inner from the value type. Coalesce flattens.)
                .frame(
                    minWidth: MainWindowFramePolicy.minimumContentSize.width,
                    minHeight: MainWindowFramePolicy.minimumContentSize.height
                )
                .toggleStyle(.burinCheckbox)
                .background(LocalAgentAttachWindowBootstrap())
                .background(HandoffWindowBootstrap())
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
        }
        .defaultSize(width: 1280, height: 800)

        Window(L10n.LocalAgentAttach.windowTitle, id: LocalAgentAttachWindow.id) {
            LocalAgentAttachView()
                .toggleStyle(.burinCheckbox)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
        }
        .defaultSize(width: 920, height: 620)

        .commands {
            // File menu
            CommandGroup(after: .newItem) {
                menuItem(notification: .openFolder, shortcut: "o")
                Button(L10n.Worktrees.addWorkspaceRoot) {
                    NotificationCenter.default.post(name: .addRootToWorkspace, object: nil)
                }
                Button(L10n.Worktrees.reanchorWorkspace) {
                    NotificationCenter.default.post(name: .reanchorWorkspace, object: nil)
                }
                Button(L10n.Menu.openRepoWithHandoff) {
                    NotificationCenter.default.post(name: .openRepoWithHandoff, object: nil)
                }

                Menu(L10n.Menu.recentProjects) {
                    if recentProjects.recentProjects.isEmpty {
                        Text(L10n.Menu.noRecentProjects)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(recentProjects.recentProjects.prefix(10)) { project in
                            Button(action: {
                                NotificationCenter.default.post(
                                    name: .openRecentProject,
                                    object: nil,
                                    userInfo: ["path": project.path]
                                )
                            }, label: {
                                Text(project.name)
                            })
                        }

                        Divider()

                        Button(L10n.Menu.clearRecentProjects) {
                            recentProjects.clearAll()
                        }
                    }
                }

                Divider()

                menuItem(notification: .newProject, shortcut: "n", modifiers: [.command, .shift])
                menuItem(notification: .newFile, shortcut: "n")

                Divider()

                menuItem(notification: .closeTab, shortcut: "w")

                Divider()

                menuItem(notification: .saveFile, shortcut: "s")
                menuItem(notification: .saveAllFiles, shortcut: "s", modifiers: [.command, .shift])
                Button(L10n.Menu.revealProjectInFinder) {
                    NotificationCenter.default.post(name: .revealProjectInFinder, object: nil)
                }

                Divider()

                // Import Pack — surfaces the `.harnpack` import flow (#909).
                // No keyboard shortcut by default; users invoke via the
                // menu. Chat-driven `/import-pack` uses the Rust TUI command
                // surface and the same Harn preview/run contract.
                Button(L10n.Menu.importPack) {
                    NotificationCenter.default.post(name: .openImportPackPicker, object: nil)
                }
            }

            // Edit menu additions
            CommandGroup(after: .pasteboard) {
                EditMenuItems()
            }

            // Go menu
            CommandMenu("Go") { GoMenuItems() }

            // View menu
            CommandGroup(after: .toolbar) {
                menuItem(notification: .toggleFileSidebar, shortcut: "s", modifiers: [.command, .control])
                menuItem(notification: .toggleTerminal, shortcut: "`")
                menuItem(notification: .newTerminalTab, shortcut: "t", modifiers: [.command, .shift])
                menuItem(notification: .toggleSidebar, shortcut: "b")
                menuItem(notification: .toggleBlame, shortcut: "b", modifiers: [.command, .option])
                menuItem(notification: .toggleDiffView, shortcut: "d", modifiers: [.command, .shift])

                Divider()

                transcriptDensityMenu

                Divider()

                menuItem(notification: .toggleDebugBar, shortcut: "d", modifiers: [.command, .option])
                menuItem(notification: .toggleSessionPane, shortcut: "s", modifiers: [.command, .option])
                menuItem(notification: .showHarnLogs, shortcut: "l", modifiers: [.command, .option])
                menuItem(notification: .togglePerformanceOverlay, shortcut: "p", modifiers: [.command, .option])

                Divider()

                menuItem(notification: .zoomIn, shortcut: "+")
                menuItem(notification: .zoomOut, shortcut: "-")
                menuItem(notification: .zoomReset, shortcut: "0")

                Divider()

                menuItem(notification: .splitEditorRight, shortcut: "\\")
                menuItem(notification: .splitEditorDown, shortcut: "\\", modifiers: [.command, .shift])
            }

            // Source Control menu
            CommandMenu("Source Control") {
                menuItem(notification: .gitCommit, shortcut: "c", modifiers: [.command, .shift])
                menuItem(notification: .gitPush, shortcut: "u", modifiers: [.command, .shift])

                Button(L10n.Menu.pull) {
                    NotificationCenter.default.post(name: .gitPull, object: nil)
                }

                Divider()

                // Cmd+Shift+D belongs to View > Toggle diff view, for the same
                // reason as Send selection to AI above (#6246).
                menuItem(notification: .projectDiff, shortcut: "d", modifiers: [.command, .shift, .option])
                Button(L10n.Menu.reviewAgentChanges) {
                    NotificationCenter.default.post(name: .openAgentReview, object: nil)
                }

                Divider()

                Button(L10n.Menu.manageWorktrees) {
                    NotificationCenter.default.post(name: .manageWorktrees, object: nil)
                }
            }

            // AI menu
            CommandMenu("AI") {
                menuItem(notification: .focusAIChat, shortcut: "l")
                // Cmd+Option+L belongs to View > Show output. AppKit delivers a
                // duplicated key equivalent to one menu item, so sharing the chord
                // left this one advertising a shortcut that never fired (#6246).
                menuItem(notification: .sendSelectionToAI, shortcut: "l", modifiers: [.command, .control])
                menuItem(notification: .inlineAIEdit, shortcut: "k")
                menuItem(notification: .exportConversation, shortcut: "e", modifiers: [.command, .shift])

                Divider()

                menuItem(notification: .focusAgentPane1, shortcut: "1")
                menuItem(notification: .focusAgentPane2, shortcut: "2")
                menuItem(notification: .focusAgentPane3, shortcut: "3")
                menuItem(notification: .focusAgentPane4, shortcut: "4")

                Divider()

                Button(L10n.Menu.analyzeProjectConventions) {
                    NotificationCenter.default.post(name: .analyzeProjectConventions, object: nil)
                }

                Button(L10n.Menu.planMode) {
                    NotificationCenter.default.post(name: .startPlanMode, object: nil)
                }

                Divider()

                LocalAgentAttachMenuButton()
                if FeatureFlags.shared.isVisible(.ipadCompanion) {
                    CompanionMenuButton()
                }
            }

            CommandMenu("Debug") { DebugMenuItems() }

            // Settings
            CommandGroup(replacing: .appSettings) {
                menuItem(notification: .openSettings, shortcut: ",")
                Button(L10n.Menu.browseExtensions) {
                    NotificationCenter.default.post(name: .extensionBrowser, object: nil)
                }
            }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(L10n.StatusBar.about) {
                    NotificationCenter.default.post(name: .showAbout, object: nil)
                }
                if appUpdater.isConfigured {
                    Button(L10n.Menu.checkForUpdates, action: appUpdater.checkForUpdates)
                        .disabled(!appUpdater.canCheckForUpdates)
                }
            }

            CommandMenu("Run") {
                menuItem(notification: .runSelectedConfiguration, shortcut: "r")
                menuItem(notification: .runLastBuildCommand, shortcut: "b", modifiers: [.command, .shift])
                Button(L10n.Menu.editRunConfigurations) {
                    NotificationCenter.default.post(name: .editRunConfigurations, object: nil)
                }
            }

            // Help (here because the first `.commands` block is at SwiftUI's
            // ten-item builder limit)
            CommandGroup(after: .help) {
                Button(L10n.ReportProblem.menuItem) {
                    NotificationCenter.default.post(name: .reportProblem, object: nil)
                }
            }
        }
    }

    /// View → Transcript Density: the three levels as radio items, plus the
    /// cycling command that carries the shortcut. The radio items read the live
    /// store so the check mark follows a change made from the toolbar or the
    /// TUI. `⌘⌥T` rather than the design document's `⌘⇧D`: that chord is
    /// Toggle Diff View, and T echoes the terminal app's `ctrl+t`.
    private var transcriptDensityMenu: some View {
        Menu(L10n.TranscriptDensity.title) {
            TranscriptDensityMenuItems(store: transcriptDensity)
            Divider()
            menuItem(notification: .cycleTranscriptDensity, shortcut: "t", modifiers: [.command, .option])
        }
    }

    /// Dispatches `burin://` URLs to the right surface. Known
    /// shapes today: open project (`burin://open?path=...`),
    /// workspace handoff (`burin://handoff/?envelope=...`), MCP OAuth
    /// callback (`burin://mcp/oauth?...`), and local agent session
    /// locator (`burin://session/<id>?...` or `burin://attach/...`),
    /// plus assistive commands (`burin://assistive/...`).
    private func handleIncomingURL(_ url: URL) {
        // SwiftUI delivers a document opened through LaunchServices (Finder,
        // the Dock, `open -a`) to `onOpenURL`, so the app delegate's
        // `application(_:openFiles:)` never sees it (bc#9439).
        if url.isFileURL {
            if let action = BurinFileOpenResolver.action(for: url) {
                SystemIntegrationActionDispatcher.dispatch(action)
            }
            return
        }
        guard url.scheme == "burin" else { return }
        if AssistiveCommandRouter.route(url) {
            return
        }
        do {
            if let envelope = try HandoffEnvelope.decode(fromDeepLink: url) {
                HandoffLaunchStore.shared.launch(envelope)
                return
            }
        } catch {
            NotificationManager.shared.addNotification(
                .error("Could not open handoff link", detail: error.localizedDescription)
            )
            return
        }
        if let action = SystemIntegrationURLRouter.action(for: url) {
            SystemIntegrationActionDispatcher.dispatch(action)
            return
        }
        if let locator = LocalAgentSessionLocator(url: url) {
            // F4 security guard: a burin:// session locator can carry a
            // remote `server=` and/or an attacker-supplied `token=`. Silent
            // adoption would let any browser link aim the attach window at
            // an attacker-controlled host and steal subsequent prompts/code.
            // Require explicit user confirmation when the URL points off
            // loopback OR carries a token at all.
            if LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator) {
                LocalAgentSessionLocatorTrustGate.confirm(locator: locator) { approved in
                    if approved {
                        LocalAgentAttachWindow.open(with: locator)
                    }
                }
            } else {
                LocalAgentAttachWindow.open(with: locator)
            }
            return
        }
        Task {
            switch await HarnMCPOAuthCallbackRegistry.shared.complete(redirectURL: url) {
            case .completed:
                break
            case .failed(_, let message):
                NotificationManager.shared.addNotification(.error("MCP authorization failed", detail: message))
            case .notHandled:
                _ = await MCPConnectionService.shared.handleOAuthCallback(url: url)
            }
        }
    }
}

/// A menu item for a command in `spec/keybinding-catalog.json`.
///
/// The label is not a parameter: it comes from the catalog, like the palette's
/// and the shortcut list's (#6365). The documentation check reads these call
/// sites, so the key stays a literal. `CommandMenuItem` shows the person's own
/// key when they have remapped the command.
@MainActor
func menuItem(
    notification name: Notification.Name,
    shortcut key: String,
    modifiers: EventModifiers = .command
) -> CommandMenuItem {
    CommandMenuItem(name: name, defaultKey: CommandKey(key: key, modifiers: modifiers))
}

/// Burin's part of the Edit menu, below Paste.
struct EditMenuItems: View {
    var body: some View {
        Divider()

        Menu(L10n.FindReplace.find) {
            menuItem(notification: .findInFile, shortcut: "f")
            menuItem(notification: .findNext, shortcut: "g")
            menuItem(notification: .findPrevious, shortcut: "g", modifiers: [.command, .shift])
            Divider()
            menuItem(notification: .openProjectSearch, shortcut: "f", modifiers: [.command, .shift])
        }

        Divider()

        menuItem(notification: .toggleLineComment, shortcut: "/")
        menuItem(notification: .renameSymbol, shortcut: "f2", modifiers: [])
        menuItem(notification: .triggerSuggestions, shortcut: " ", modifiers: .control)

        Divider()

        menuItem(notification: .foldAtCursor, shortcut: "]", modifiers: [.command, .option])
        menuItem(notification: .unfoldAtCursor, shortcut: "[", modifiers: [.command, .option])
    }
}

/// Everything that moves you somewhere else.
struct GoMenuItems: View {
    var body: some View {
        menuItem(notification: .navigateBack, shortcut: "-", modifiers: .control)
        menuItem(notification: .navigateForward, shortcut: "-", modifiers: [.control, .shift])

        Divider()

        menuItem(notification: .commandPalette, shortcut: "p")
        menuItem(notification: .actionPalette, shortcut: "p", modifiers: [.command, .shift])
        menuItem(notification: .symbolSearch, shortcut: "t")
        // Command-G is Find Next in every Mac app, so this takes Control-G,
        // as in VS Code for the Mac. Xcode's Command-L focuses the chat here.
        menuItem(notification: .goToLine, shortcut: "g", modifiers: .control)

        Divider()

        menuItem(notification: .gotoDefinition, shortcut: "f12", modifiers: [])
        menuItem(notification: .peekDefinition, shortcut: "f12", modifiers: .option)
        menuItem(notification: .findReferences, shortcut: "f12", modifiers: .shift)

        Divider()

        menuItem(notification: .previousTab, shortcut: "[", modifiers: [.command, .shift])
        menuItem(notification: .nextTab, shortcut: "]", modifiers: [.command, .shift])

        Divider()

        Button(L10n.Menu.burinHome) {
            NotificationCenter.default.post(name: .openHomeDashboard, object: nil)
        }
        if FeatureFlags.shared.isVisible(.workbenchPortal) {
            Button("Open Workbench Portal") {
                BurinWorkbenchPortalLauncher.openInBrowser()
            }
            .keyboardShortcut("p", modifiers: [.command, .control])
        }
    }
}

/// Starts, steps and stops the debugger. Items the session cannot use are dim.
struct DebugMenuItems: View {
    @ObservedObject var debugger: DebugManager = .shared

    var body: some View {
        Button(L10n.Menu.debugCurrentFile) {
            NotificationCenter.default.post(name: .debugPlayCurrent, object: nil)
        }
        .disabled(debugger.isDebugging)

        Divider()

        menuItem(notification: .debugContinue, shortcut: "f5", modifiers: [])
            .disabled(!DebugCommand.resume.isAvailable(in: debugger))
        menuItem(notification: .debugPause, shortcut: "y", modifiers: [.command, .control])
            .disabled(!DebugCommand.pause.isAvailable(in: debugger))
        menuItem(notification: .debugStepOver, shortcut: "f6", modifiers: [])
            .disabled(!DebugCommand.stepOver.isAvailable(in: debugger))
        menuItem(notification: .debugStepIn, shortcut: "f7", modifiers: [])
            .disabled(!DebugCommand.stepIn.isAvailable(in: debugger))
        menuItem(notification: .debugStepOut, shortcut: "f8", modifiers: [])
            .disabled(!DebugCommand.stepOut.isAvailable(in: debugger))
        Button(L10n.Debug.restart) { Task { await debugger.restart() } }
            .disabled(!debugger.isDebugging)
        menuItem(notification: .debugStop, shortcut: "f5", modifiers: .shift)
            .disabled(!DebugCommand.stop.isAvailable(in: debugger))

        Divider()

        menuItem(notification: .toggleBreakpoint, shortcut: "f9", modifiers: [])

        if FeatureFlags.shared.isVisible(.debugMenu) {
            Divider()
            menuItem(notification: .openHarnNotebook, shortcut: "h", modifiers: [.command, .shift])
            Button(L10n.Menu.showEngineVersion) {
                NotificationCenter.default.post(name: .showEngineVersion, object: nil)
            }
        }
    }
}

/// Bridge for opening the singleton native attach window. Holds the
/// SwiftUI `OpenWindowAction` registered by `LocalAgentAttachWindowBootstrap`
/// so non-View call sites (the burin:// URL handler, AppDelegate hooks)
/// can trigger the window without an Environment binding. Pending
/// session locators are queued on `pendingLocator`; the attach view's
/// `onAppear`/`onChange` drains them, so we don't have to race the
/// post against window presentation.
@MainActor
final class LocalAgentAttachWindow: ObservableObject {
    static let id = "burin.localAgentAttach"
    static let shared = LocalAgentAttachWindow()

    var openAction: OpenWindowAction?
    @Published var pendingLocator: LocalAgentSessionLocator?

    /// Opens the attach window. If a locator is supplied, the view
    /// adopts it (base URL, token, focused session) on its next appear.
    static func open(with locator: LocalAgentSessionLocator? = nil) {
        Task { @MainActor in
            if let locator {
                shared.pendingLocator = locator
            }
            shared.openAction?(id: LocalAgentAttachWindow.id)
        }
    }
}

/// Captures the `OpenWindowAction` Environment value so off-View call
/// sites can trigger the singleton attach window. Sits in the main
/// WindowGroup's view tree as a zero-size invisible view.
struct LocalAgentAttachWindowBootstrap: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                LocalAgentAttachWindow.shared.openAction = openWindow
            }
    }
}

/// SwiftUI menu button that opens the attach window via the
/// environment-injected `OpenWindowAction`. Keeps the App body free of
/// the bridge singleton lookup.
struct LocalAgentAttachMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(L10n.LocalAgentAttach.menuLabel) {
            openWindow(id: LocalAgentAttachWindow.id)
        }
        .keyboardShortcut("a", modifiers: [.command, .option])
    }
}

// Notification names for menu bar → view communication
extension Notification.Name {

    // MARK: - File & Project
    static let openFolder = Notification.Name("burin.openFolder")
    /// Posted after a project root becomes active (open or switch). The
    /// `userInfo["projectPath"]` is the absolute root. App-level services that
    /// need the live project context — e.g. the feature-flag refresher — observe
    /// this to re-evaluate against the new project.
    static let projectDidOpen = Notification.Name("burin.projectDidOpen")
    static let revealProjectInFinder = Notification.Name("burin.revealProjectInFinder")
    static let openRecentProject = Notification.Name("burin.openRecentProject")
    static let newProject = Notification.Name("burin.newProject")
    static let newFile = Notification.Name("burin.newFile")
    static let closeTab = Notification.Name("burin.closeTab")
    static let saveFile = Notification.Name("burin.saveFile")
    static let saveAllFiles = Notification.Name("burin.saveAllFiles")
    static let openSettings = Notification.Name("burin.openSettings")
    static let openProjectSearch = Notification.Name("burin.openProjectSearch")
    static let addHook = Notification.Name("burin.addHook")
    /// File → Import Pack… — open the .harnpack picker (#909).
    static let openImportPackPicker = Notification.Name("burin.openImportPackPicker")

    // MARK: - Navigation & Tabs
    static let goToLine = Notification.Name("burin.goToLine")
    static let navigateBack = Notification.Name("burin.navigateBack")
    static let navigateForward = Notification.Name("burin.navigateForward")
    static let previousTab = Notification.Name("burin.previousTab")
    static let nextTab = Notification.Name("burin.nextTab")
    static let symbolSearch = Notification.Name("burin.symbolSearch")
    static let openHomeDashboard = Notification.Name("burin.openHomeDashboard")
    /// Opens the cross-repo planning sheet.
    static let composeDayPlan = Notification.Name("burin.composeDayPlan")

    /// Posted from the Day Plan panel's "Hand to agent" footer button.
    /// Payload includes the encoded `DayPlan` under the `"plan"` key.
    static let handDayPlanToAgent = Notification.Name("burin.handDayPlanToAgent")
    /// Posted from the markdown plan editor when the approved plan should run.
    /// Payload includes the encoded `MarkdownPlanDocument` under the `"plan"` key.
    static let handMarkdownPlanToAgent = Notification.Name("burin.handMarkdownPlanToAgent")
    /// Posted by the Day Plan panel after user edits to an active plan.
    static let dayPlanUserDidEdit = Notification.Name("burin.dayPlanUserDidEdit")
    /// Posted by the markdown plan editor after user edits to an active plan.
    static let markdownPlanUserDidEdit = Notification.Name("burin.markdownPlanUserDidEdit")
    /// Posted by `ConversationManager` when agent-emitted plan status changes
    /// are folded back into the active Day Plan.
    static let dayPlanStateDidChange = Notification.Name("burin.dayPlanStateDidChange")

    // MARK: - View & Layout
    static let toggleTerminal = Notification.Name("burin.toggleTerminal")
    static let newTerminalTab = Notification.Name("burin.newTerminalTab")
    /// The assistant panel. `toggleFileSidebar` is the sidebar with the files.
    static let toggleSidebar = Notification.Name("burin.toggleSidebar")
    static let toggleFileSidebar = Notification.Name("burin.toggleFileSidebar")
    static let toggleBlame = Notification.Name("burin.toggleBlame")
    static let toggleDiffView = Notification.Name("burin.toggleDiffView")
    static let cycleTranscriptDensity = Notification.Name("burin.cycleTranscriptDensity")
    static let zoomIn = Notification.Name("burin.zoomIn")
    static let zoomOut = Notification.Name("burin.zoomOut")
    static let zoomReset = Notification.Name("burin.zoomReset")
    static let splitEditorRight = Notification.Name("burin.splitEditorRight")
    static let splitEditorDown = Notification.Name("burin.splitEditorDown")
    static let runSelectedConfiguration = Notification.Name("burin.runSelectedConfiguration")
    static let editRunConfigurations = Notification.Name("burin.editRunConfigurations")

    // MARK: - Editor
    static let findInFile = Notification.Name("burin.findInFile")
    static let findNext = Notification.Name("burin.findNext")
    static let findPrevious = Notification.Name("burin.findPrevious")
    static let triggerSuggestions = Notification.Name("burin.triggerSuggestions")
    static let scrollToFindMatch = Notification.Name("burin.scrollToFindMatch")
    static let setEditorSelections = Notification.Name("burin.setEditorSelections")
    static let editorSelectionsChanged = Notification.Name("burin.editorSelectionsChanged")
    static let editorScrollToLine = Notification.Name("burin.editorScrollToLine")
    static let editorFlashLine = Notification.Name("burin.editorFlashLine")
    static let editorPeekDefinition = Notification.Name("burin.editorPeekDefinition")
    static let editorCursorMoved = Notification.Name("burin.editorCursorMoved")
    static let editorVisibleRangeChanged = Notification.Name("burin.editorVisibleRangeChanged")
    static let editorContentDidChange = Notification.Name("burin.editorContentDidChange")
    /// The language server now has the current text of `userInfo["filePath"]`: ask it again.
    static let editorTextSettled = Notification.Name("burin.editorTextSettled")
    static let probeTypecheckSelection = Notification.Name("burin.probeTypecheckSelection")

    // MARK: - AI & Agent
    static let focusAIChat = Notification.Name("burin.focusAIChat")
    static let quickSteerCommand = Notification.Name("burin.quickSteerCommand")
    static let sendSelectionToAI = Notification.Name("burin.sendSelectionToAI")
    static let inlineAIEdit = Notification.Name("burin.inlineAIEdit")
    static let loadSkillFromPalette = Notification.Name("burin.loadSkillFromPalette")
    static let openAgentContextWorkbench = Notification.Name("burin.openAgentContextWorkbench")
    static let insertPromptLibrarianFragment = Notification.Name("burin.insertPromptLibrarianFragment")
    static let analyzeProjectConventions = Notification.Name("burin.analyzeProjectConventions")
    static let captureHumanHypothesis = Notification.Name("burin.captureHumanHypothesis")
    static let cycleOutputStyle = Notification.Name("burin.cycleOutputStyle")
    static let commandPalette = Notification.Name("burin.commandPalette")
    static let actionPalette = Notification.Name("burin.actionPalette")
    static let runLastBuildCommand = Notification.Name("burin.runLastBuildCommand")
    static let ambientAdvisorSettingsDidChange = Notification.Name("burin.ambientAdvisorSettingsDidChange")

    static let exportConversation = Notification.Name("burin.exportConversation")
    static let modelChanged = Notification.Name("burin.modelChanged")
    static let startPlanMode = Notification.Name("burin.startPlanMode")
    static let agentFilesChanged = Notification.Name("burin.agentFilesChanged")
    static let agentTurnCompleted = Notification.Name("burin.agentTurnCompleted")
    /// Open the unified agent-edit review surface for the whole pending
    /// changeset. Posted by Source Control > Review Agent Changes and the
    /// in-editor pending-edits banner so every entry point lands on one sheet.
    static let openAgentReview = Notification.Name("burin.openAgentReview")
    static let focusAIChatInput = Notification.Name("burin.focusAIChatInput")
    static let focusAgentPane1 = Notification.Name("burin.focusAgentPane1")
    static let focusAgentPane2 = Notification.Name("burin.focusAgentPane2")
    static let focusAgentPane3 = Notification.Name("burin.focusAgentPane3")
    static let focusAgentPane4 = Notification.Name("burin.focusAgentPane4")
    static let addRootToWorkspace = Notification.Name("burin.addRootToWorkspace")
    static let reanchorWorkspace = Notification.Name("burin.reanchorWorkspace")
    static let openRepoWithHandoff = Notification.Name("burin.openRepoWithHandoff")
    static let getEditorSelection = Notification.Name("burin.getEditorSelection")
    static let editorSelectionResult = Notification.Name("burin.editorSelectionResult")
    static let getEditorSelectionForInlineEdit = Notification.Name("burin.getEditorSelectionForInlineEdit")
    static let editorSelectionForInlineEdit = Notification.Name("burin.editorSelectionForInlineEdit")
    static let applyInlineEdit = Notification.Name("burin.applyInlineEdit")
    static let reviewWithAI = Notification.Name("burin.reviewWithAI")

    // MARK: - Menu names for editor and debugger commands
    // `MenuCommand` sends these to the focused editor or the debugger. Nothing
    // posts them.
    static let gotoDefinition = Notification.Name("burin.gotoDefinition")
    static let peekDefinition = Notification.Name("burin.peekDefinition")
    static let findReferences = Notification.Name("burin.findReferences")
    static let renameSymbol = Notification.Name("burin.renameSymbol")
    static let toggleLineComment = Notification.Name("burin.editor.toggleLineComment")
    static let foldAtCursor = Notification.Name("burin.editor.fold")
    static let unfoldAtCursor = Notification.Name("burin.editor.unfold")
    static let toggleBreakpoint = Notification.Name("burin.toggleBreakpoint")
    static let debugContinue = Notification.Name("burin.debugContinue")
    static let debugPause = Notification.Name("burin.debugPause")
    static let debugStepOver = Notification.Name("burin.debugStepOver")
    static let debugStepIn = Notification.Name("burin.debugStepIn")
    static let debugStepOut = Notification.Name("burin.debugStepOut")
    static let debugStop = Notification.Name("burin.debugStop")

    // MARK: - Code Application
    static let applyCodeReplaceSelection = Notification.Name("burin.applyCodeReplaceSelection")
    static let applyCodeInsertAtCursor = Notification.Name("burin.applyCodeInsertAtCursor")
    static let applyCodeCreateNewFile = Notification.Name("burin.applyCodeCreateNewFile")

    // MARK: - Git & Version Control
    static let gitCommit = Notification.Name("burin.gitCommit")
    static let gitPush = Notification.Name("burin.gitPush")
    static let gitPull = Notification.Name("burin.gitPull")
    static let projectDiff = Notification.Name("burin.projectDiff")
    static let commitDetected = Notification.Name("burin.commitDetected")
    static let reviewBranch = Notification.Name("burin.reviewBranch")
    static let pairReview = Notification.Name("burin.pairReview")
    static let manageWorktrees = Notification.Name("burin.manageWorktrees")

    // MARK: - Debug
    static let debugNavigateToLine = Notification.Name("burin.debugNavigateToLine")
    static let debugBreakpointsChanged = Notification.Name("burin.debugBreakpointsChanged")
    static let startDebugging = Notification.Name("burin.startDebugging")
    static let toggleDebugSidebar = Notification.Name("burin.toggleDebugSidebar")
    static let toggleDebugBar = Notification.Name("burin.toggleDebugBar")
    static let toggleSessionPane = Notification.Name("burin.toggleSessionPane")
    static let showHarnLogs = Notification.Name("burin.showHarnLogs")
    static let togglePerformanceOverlay = Notification.Name("burin.togglePerformanceOverlay")
    static let openHarnNotebook = Notification.Name("burin.openHarnNotebook")
    static let debugPlayCurrent = Notification.Name("burin.debugPlayCurrent")
    /// Posted from the Debug menu's "Show Engine Version…" item.
    /// Triggers an NSAlert showing the result of running the resolved
    /// Harn VM binary with `--version`.
    static let showEngineVersion = Notification.Name("burin.showEngineVersion")

    // MARK: - LSP
    static let restartCurrentLSP = Notification.Name("burin.restartCurrentLSP")
    static let restartAllLSP = Notification.Name("burin.restartAllLSP")
    static let showLSPStatus = Notification.Name("burin.showLSPStatus")

    // MARK: - Canvas
    static let openCanvas = Notification.Name("burin.openCanvas")
    static let createCanvas = Notification.Name("burin.createCanvas")
    static let fileTreeOpenPreview = Notification.Name("burin.fileTreeOpenPreview")
    static let fileTreeOpenPermanent = Notification.Name("burin.fileTreeOpenPermanent")
    static let previewTabPromote = Notification.Name("burin.previewTabPromote")

    // MARK: - App
    static let showAbout = Notification.Name("burin.showAbout")
    static let extensionBrowser = Notification.Name("burin.extensionBrowser")
    static let extensionCommandExecute = Notification.Name("burin.extensionCommandExecute")
    static let openWorkflowNotification = Notification.Name("burin.openWorkflowNotification")
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var logSinkToken: BurinLogSinkToken?
    /// Whether the IDE is currently the foreground app. Kept in sync by the
    /// activate/resign delegate callbacks. Notifiers read
    /// `NSApplication.shared.isActive` at fire time to avoid state drift; this
    /// mirror exists for any caller that needs a cheap synchronous read.
    private(set) var isActive = false
    private let servicesProvider = BurinServicesProvider()
    private let logger = BurinLogger(subsystem: "com.burin.code", category: "AppDelegate")

    func applicationWillFinishLaunching(_ notification: Notification) {
        ProcessSignalSupport.ignoreSIGPIPE()

        // Apply the persisted conversation-language preference before
        // SwiftUI initializes any view — Foundation reads AppleLanguages
        // exactly once when bundles resolve their first localized string,
        // so anything later than this runs against the wrong catalog.
        ConversationLanguagePreference.applyAtLaunch()

        // Choose the theme before any window reads a color.
        _ = ThemeManager.shared

        // Bootstrap structured crash reporting before anything else can
        // throw. Reads the consent flag from UserDefaults / env, installs
        // the Apple uncaught-exception handler when consent is granted,
        // and registers a no-op reporter otherwise.
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        CrashReporting.bootstrap(host: "BurinApp", appVersion: appVersion)

        // Register as a regular GUI app (gets its own menu bar and dock icon)
        NSApplication.shared.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tee Harn-related BurinLogger records into the Output tab.
        logSinkToken = BurinLogger.registerSink { subsystem, category, level, message in
            // BurinCore owns which categories reach the person; this sink only
            // renders them. The list used to live here as a substring test, so
            // a new user-facing category was silently dropped unless its name
            // happened to contain one of four words.
            guard BurinLogger.reachesTheUser(subsystem: subsystem, category: category) else {
                return
            }
            let logLevel: HarnLogLevel
            switch level {
            case .debug: logLevel = .debug
            case .info:  logLevel = .info
            case .warning: logLevel = .warn
            case .error: logLevel = .error
            }
            Task { @MainActor in
                HarnLogStream.shared.append(
                    source: .burinLogger(category),
                    level: logLevel,
                    message: message
                )
            }
        }

        // Register bundled fonts (e.g. JetBrains Mono Nerd Font)
        FontManager.shared.registerBundledFonts()
        let canUseNotifications = !EditorAutomationSettings.isEnabled && SystemNotificationSupport.canUseUserNotifications()
        if canUseNotifications {
            UNUserNotificationCenter.current().delegate = self
        } else if !EditorAutomationSettings.isEnabled {
            logger.info("Skipping UserNotifications setup because Burin is not running from an app bundle")
        }

        // Crash detection: check before overwriting PID
        CrashDetectionService.shared.checkForCrash()
        CrashDetectionService.shared.writePID()

        // Start periodic auto-save
        AutoSaveService.shared.start()

        NSApplication.shared.servicesProvider = servicesProvider
        NSUpdateDynamicServices()

        // Bring to front
        NSApplication.shared.activate(ignoringOtherApps: true)

        DispatchQueue.main.async {
            if let window = NSApplication.shared.windows.first {
                window.makeKeyAndOrderFront(nil)
                // Preserve valid saved geometry while repairing any edges invalidated
                // by display, scaling, menu-bar, or Dock changes.
                MainWindowFramePolicy.restoreAndClamp(window)
                // Don't allow dragging from arbitrary background areas — only the title bar
                window.isMovableByWindowBackground = false
            }
        }

        // Wire the on-disk session registry cache before rehydrating, so
        // any subsequent writes are persisted. Then rehydrate the in-memory
        // registry from the cache so the menu-bar live count reflects
        // sessions that were already running when the IDE was last quit —
        // before the live `harn serve api` re-attach completes.
        let persistentRegistry = PersistentSessionRegistry()
        let cachedSnapshot = persistentRegistry.load()
        HarnSessionRegistry.shared.persistentCache = persistentRegistry
        HarnSessionRegistry.shared.rehydrate(from: cachedSnapshot)

        // Surface the live agent count in the menu bar regardless of
        // which window is focused, and start watching for terminal-state
        // transitions so completion notifications fire even when the IDE
        // is in the background.
        LiveSessionStatusItem.shared.install()
        BackgroundCompletionNotifier.shared.install()

        Task { @MainActor in
            SpotlightIndexingService.shared.indexRecentProjects(RecentProjectsManager.shared.recentProjects)
        }
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let url = URL(string: identifier),
              let action = SystemIntegrationURLRouter.action(for: url) else {
            return false
        }
        SystemIntegrationActionDispatcher.dispatch(action)
        return true
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        dispatchFileOpenURLs([URL(fileURLWithPath: filename)])
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let handled = dispatchFileOpenURLs(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: handled ? .success : .failure)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return UnsavedChangesManager.shared.promptForUnsavedChanges()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        isActive = true
    }

    func applicationDidResignActive(_ notification: Notification) {
        isActive = false
        AutoSaveService.shared.saveOnFocusLoss()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Stop auto-save and clear PID (graceful shutdown)
        AutoSaveService.shared.stop()
        CrashDetectionService.shared.clearPID()

        // Graceful shutdown should not create a new recovery session.
        UnsavedChangesManager.shared.clearCache()

        logSinkToken?.unregister()
        logSinkToken = nil

        LiveSessionStatusItem.shared.teardown()

        // In external_serve mode the supervised `harn serve api` is its
        // own process group and stays running across IDE quits, so an
        // active 20+ minute agent loop keeps making progress. We only
        // detach the in-IDE view of those sessions — the external server's
        // `/v1/sessions` listing remains the source of truth and the next
        // IDE launch re-attaches via `ExternalHarnRuntime.attachIfHealthy`.
        //
        // In in_process mode there is no external runtime to inherit the
        // work, so the legacy `terminateAll()` semantics apply.
        //
        // Called synchronously: the registry is `@MainActor` and we're
        // already on the main thread inside `applicationWillTerminate`,
        // so dispatching to a Task here would race the actual process
        // exit and the disk flush in `PersistentSessionRegistry` might
        // never complete. The shared cache uses `saveSync` underneath via
        // a serial queue, but the queue submission itself must happen
        // before we return from this delegate method.
        switch LocalAgentServerSettings.runtimeMode {
        case .externalServe:
            HarnSessionRegistry.shared.detachAllExternal()
        case .inProcess:
            HarnSessionRegistry.shared.terminateAll()
        }
        // Block briefly to make sure the background queue used by
        // PersistentSessionRegistry has fsync'd the final snapshot before
        // we return from this delegate method and the process exits.
        HarnSessionRegistry.shared.persistentCache?.flush()
        // A Harn child keeps running a busy turn after its stdin closes, so
        // stop every child this IDE launched instead of orphaning it.
        ChildProcessLaunch.terminateLiveChildren()
    }

    @discardableResult
    private func dispatchFileOpenURLs(_ urls: [URL]) -> Bool {
        let actions = urls.compactMap { BurinFileOpenResolver.action(for: $0) }
        guard !actions.isEmpty else { return false }
        Task { @MainActor in
            for action in actions {
                SystemIntegrationActionDispatcher.dispatch(action)
            }
        }
        return true
    }

    /// macOS asks this only for notifications arriving while Burin is the
    /// foreground app, so the focus gate is evaluated with `isActive: true`.
    /// Returning `[]` suppresses the banner and its sound but still delivers the
    /// notification, so Notification Center history and the `didReceive`
    /// click-through below survive a user who turned banners off.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        NotificationPresentation.decide(
            settings: NotificationSettings.load(),
            userInfo: notification.request.content.userInfo,
            isActive: true
        ).presentationOptions
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo.reduce(
            into: [String: String]()
        ) { result, entry in
            guard let key = entry.key as? String, let value = entry.value as? String else { return }
            result[key] = value
        }
        guard userInfo["workflow_notification_id"] != nil else { return }
        await MainActor.run {
            if userInfo["session_id"] == userInfo["workflow_notification_id"] {
                if let action = BackgroundCompletionNotificationRoute.action(
                    userInfo: userInfo,
                    entries: HarnSessionRegistry.shared.entries,
                    sessionIDFromRunRecord: HarnSessionInspector.sessionIDFromRunView
                ) {
                    SystemIntegrationActionDispatcher.dispatch(action)
                } else {
                    NotificationManager.shared.addNotification(
                        .error("Could not open agent run", detail: "Its recorded session is unavailable.")
                    )
                }
                return
            }
            NotificationCenter.default.post(
                name: .openWorkflowNotification,
                object: nil,
                userInfo: userInfo
            )
        }
    }
}
