//
//  EditorView+Debug.swift
//  burin
//
//  Editor-side debug integration: the play-button dispatch + the view
//  modifier that routes menu / keyboard notifications into this file.
//  Consolidates the Harn-specific flow (agent-driven `.harn` launch with
//  a prompt sheet + chat-panel handoff) and the generic per-language
//  catalog flow behind one entry point: `triggerDebugForActiveFile`.
//
//  Dispatch order:
//    1. `.harn` file → prompt sheet or rerun saved prompt, then startHarn.
//    2. Catalog extension with adapter installed + source-file launch →
//       startForLanguage.
//    3. Catalog extension with adapter installed but needs a built
//       artifact (Rust/Go/C/C++/Swift/Zig/Kotlin) → launch-config editor.
//    4. Catalog extension with adapter missing → install sheet; on
//       success, re-enter step 1 so the original play intent succeeds
//       without a second click.
//

import SwiftUI
import BurinCore

/// When the debug bar is on screen: always during a session unless the person
/// hides it for that session, and between sessions only if they asked for it.
struct DebugBarVisibility: Equatable {
    private(set) var staysVisible: Bool
    private var hiddenForSession = false

    init(staysVisible: Bool) { self.staysVisible = staysVisible }

    func isVisible(isDebugging: Bool) -> Bool {
        isDebugging ? !hiddenForSession : staysVisible
    }

    mutating func toggle(isDebugging: Bool) {
        if isDebugging { hiddenForSession.toggle() } else { staysVisible.toggle() }
    }

    mutating func sessionChanged() { hiddenForSession = false }
}

/// Bundles all debug-related notification observers into a single
/// modifier so the main editor body stays under the Swift type-checker
/// ceiling. Formerly `HarnDebugObserversModifier` — generalized now
/// that play dispatches by language, not only to Harn.
struct DebugObserversModifier: ViewModifier {
    @Binding var debugBar: DebugBarVisibility
    let isDebugging: Bool
    @Binding var showSessionPane: Bool
    let paneSizes: WorkbenchPaneSizes
    @Binding var showTerminal: Bool
    @Binding var bottomPanelTab: EditorView.BottomPanelTab
    @Binding var layoutPreference: LayoutPreference
    let onPlay: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .toggleDebugBar)) { _ in
                debugBar.toggle(isDebugging: isDebugging)
                layoutPreference.keepDebugBarVisible = debugBar.staysVisible
                layoutPreference.save()
            }
            .onChange(of: isDebugging) { debugBar.sessionChanged() }
            .onReceive(NotificationCenter.default.publisher(for: .toggleSessionPane)) { _ in
                paneSizes.toggle(.sessions, &showSessionPane)
                layoutPreference.showSessionPane = showSessionPane
                layoutPreference.save()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showHarnLogs)) { _ in
                showTerminal = true
                bottomPanelTab = .output
            }
            .onReceive(NotificationCenter.default.publisher(for: .debugPlayCurrent)) { _ in
                onPlay()
            }
    }
}

extension EditorView {

    // MARK: - Sheets

    /// The debug sheets hang off the window, not the debug bar, so Debug
    /// Current File works while the bar is hidden.
    func withDebugSheets(_ content: some View) -> some View {
        content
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

    // MARK: - Runnable gating

    /// `true` when the active file can launch *some* DAP session — Harn
    /// or any language in `DAPAdapterCatalog`. Drives the debug bar's
    /// play button and keyboard shortcut.
    var isActiveFileDebuggable: Bool {
        guard let path = selectedFilePath else { return false }
        if isHarnPath(path) { return true }
        let ext = (path as NSString).pathExtension
        return DAPAdapterCatalog.shared.config(forExtension: ext) != nil
    }

    /// Legacy Harn-only gate kept for the handful of call sites that
    /// should not light up for non-Harn files (e.g. the Harn session
    /// pane's own "run" affordance).
    var isActiveFileHarnRunnable: Bool {
        selectedFilePath.map(isHarnPath) ?? false
    }

    // MARK: - Play-button dispatch

    /// Single entry point for the play button, `View` menu shortcut, and
    /// the `.debugPlayCurrent` notification. Dispatches by language,
    /// surfaces an install sheet when the adapter is missing, and hands
    /// compiled-artifact languages off to the launch-config editor.
    func triggerDebugForActiveFile() {
        guard let path = selectedFilePath else { return }

        if isHarnPath(path) {
            triggerHarnDebug(path: path)
            return
        }

        let ext = (path as NSString).pathExtension
        guard let config = DAPAdapterCatalog.shared.config(forExtension: ext) else { return }

        if DAPAdapterCatalog.shared.resolve(forLanguageId: config.languageId) == nil {
            pendingInstallConfig = config
            return
        }

        if needsLaunchEditor(for: config) {
            pendingLaunchEditorConfig = config
            return
        }

        launchForLanguage(config: config, program: path, args: [], extra: [:])
    }

    /// Rerun the last session. For Harn we replay the saved prompt; for
    /// non-Harn the active DAP session (if any) is restarted via
    /// `DebugManager.restart()`. If neither applies, fall back to the
    /// normal dispatch so the user isn't silently ignored.
    func rerunLastDebug() {
        if debugManager.isDebugging {
            Task { @MainActor in await debugManager.restart() }
            return
        }
        guard let path = selectedFilePath else { return }
        if isHarnPath(path) {
            let last = debugManager.lastDebugPrompt
            if last.isEmpty {
                showDebugPromptSheet = true
            } else {
                launchHarnDebug(task: last)
            }
            return
        }
        triggerDebugForActiveFile()
    }

    // MARK: - Post-sheet callbacks

    /// Fire the per-language launch once all inputs are known (from
    /// `DebugLaunchConfigEditor` or a direct source-file launch).
    func launchForLanguage(
        config: DAPLanguageConfig,
        program: String,
        args: [String],
        extra: [String: Any],
        cwdOverride: String? = nil
    ) {
        guard let activePath = selectedFilePath else { return }
        let projectRoot = ProjectStateManager.shared.projectRoot
            ?? URL(fileURLWithPath: activePath).deletingLastPathComponent().path
        let cwd = cwdOverride ?? projectRoot

        Task { @MainActor in
            _ = await debugManager.startForLanguage(
                filePath: activePath,
                projectRoot: cwd,
                programOverride: program == activePath ? nil : program,
                programArgs: args,
                customLaunchArgs: extra.isEmpty ? nil : extra,
                stopOnEntry: false
            )
        }
    }

    /// Called when the install sheet finishes. On success we re-enter
    /// the dispatch so the user's original play click completes without
    /// a second manual invocation.
    func onAdapterInstallFinished(_ succeeded: Bool) {
        pendingInstallConfig = nil
        guard succeeded else { return }
        // Deferred by one tick so the dismiss animation finishes before
        // we potentially present a follow-up sheet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            triggerDebugForActiveFile()
        }
    }

    // MARK: - Harn-specific flow

    /// Harn launches always flow through the agent pipeline and need a
    /// human task description. If the user has opted into "reuse last
    /// prompt" and one exists, skip the modal.
    private func triggerHarnDebug(path: String) {
        let reuseSetting = UserDefaults.standard.bool(forKey: "burin_debugReuseLastPrompt")
        let last = debugManager.lastDebugPrompt
        if reuseSetting, !last.isEmpty {
            launchHarnDebug(task: last)
        } else {
            showDebugPromptSheet = true
        }
    }

    /// Launch a `.harn` script under harn-dap with `task` as the agent
    /// prompt. Called by the prompt sheet, the chat-handoff path, and
    /// `rerunLastDebug` when the active file is Harn.
    func launchHarnDebug(task: String) {
        guard let path = selectedFilePath, isHarnPath(path) else { return }
        let projectRoot = ProjectStateManager.shared.projectRoot
            ?? URL(fileURLWithPath: path).deletingLastPathComponent().path
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        debugManager.lastDebugPrompt = trimmed

        Task { @MainActor in
            await debugManager.startHarn(
                filePath: path,
                projectRoot: projectRoot,
                task: trimmed,
                conversation: conversation,
                stopOnEntry: false
            )
        }
    }

    /// Hand control to the AI chat sidebar: focus it, open it if
    /// hidden, and arm a one-shot interceptor so the next chat
    /// submission becomes the debug session's task. Used by
    /// `DebugTaskPromptSheet.onUseChat`.
    func handDebugPromptToChat() {
        showLLMPanel = true
        layoutPreference.showLLMPanel = true
        layoutPreference.save()
        conversation.pendingChatDebugLaunch = { [self] text in
            launchHarnDebug(task: text)
        }
        NotificationCenter.default.post(name: .focusAIChatInput, object: nil)
    }

    // MARK: - Helpers

    private func isHarnPath(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".harn")
    }

    private func needsLaunchEditor(for config: DAPLanguageConfig) -> Bool {
        // Languages where "the thing to debug" is a built artifact, not
        // the source file on screen. Kept as code (not a catalog field)
        // because the branching is UI-level: only the prompt sheet cares.
        switch config.languageId {
        case "rust", "go", "c", "cpp", "swift", "zig", "kotlin": return true
        default: return false
        }
    }
}
