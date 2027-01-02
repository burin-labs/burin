//
//  DebugBarView.swift
//  burin
//
//  Thin standard debugger toolbar strip: play / pause / step / stop / restart
//  plus a Sessions toggle with an in-flight session badge. Sits above the
//  bottom panel; shown/hidden from View → Show Debug Bar.
//

import SwiftUI
import BurinCore

struct DebugBarView: View {
    @ObservedObject var debugManager: DebugManager
    @ObservedObject var sessionRegistry = HarnSessionRegistry.shared
    @Binding var showSessionPane: Bool
    /// Whether the pane is actually laid out; a narrow window can collapse it
    /// while `showSessionPane` is still set.
    var isSessionPaneVisible: Bool

    /// Called when the play button is pressed. Defaults to starting debug on
    /// the currently focused `.harn` file (looked up from ProjectStateManager).
    var onPlay: () -> Void
    /// Called when the rerun-last button is pressed. Visible when the
    /// session is idle and a saved prompt exists.
    var onRerun: () -> Void
    /// `true` when the current file has a supported debugger.
    var canPlay: Bool

    var body: some View {
        HStack(spacing: 10) {
            primaryButton
            if !debugManager.isDebugging, !debugManager.lastDebugPrompt.isEmpty, canPlay {
                rerunButton
            }
            divider
            controlButton(systemName: "pause.fill",
                          help: pauseHelp,
                          enabled: debugManager.isDebugging && !debugManager.canInspectSelectedThread) {
                Task { await debugManager.pause() }
            }
            controlButton(systemName: "arrow.right.to.line.compact",
                          help: L10n.withShortcut(L10n.Debug.stepOver, for: .debugStepOver),
                          enabled: debugManager.canInspectSelectedThread) {
                Task { await debugManager.stepOver() }
            }
            controlButton(systemName: "arrow.down.right.circle",
                          help: HarnDebugThreadPresenter.controlHelp(
                              for: .stepIn,
                              selectedThread: debugManager.selectedThread,
                              fallback: L10n.withShortcut(L10n.Debug.stepInto, for: .debugStepIn)
                          ),
                          enabled: debugManager.canInspectSelectedThread) {
                Task { await debugManager.stepIn() }
            }
            controlButton(systemName: "arrow.up.right.circle",
                          help: HarnDebugThreadPresenter.controlHelp(
                              for: .stepOut,
                              selectedThread: debugManager.selectedThread,
                              fallback: L10n.withShortcut(L10n.Debug.stepOut, for: .debugStepOut)
                          ),
                          enabled: debugManager.canInspectSelectedThread) {
                Task { await debugManager.stepOut() }
            }
            controlButton(systemName: "arrow.clockwise",
                          help: String(localized: "Restart the current debugging session from the beginning"),
                          enabled: debugManager.isDebugging) {
                Task { await debugManager.restart() }
            }
            controlButton(systemName: "stop.fill",
                          help: L10n.withShortcut(L10n.Debug.stop, for: .debugStop),
                          enabled: debugManager.isDebugging || debugManager.isUnresponsive,
                          tint: BurinColors.danger) {
                Task { await debugManager.stopSession() }
            }

            Spacer()

            statusText

            divider
            sessionsButton
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(height: 32)
        .background(BurinColors.surfaceChrome)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.5)
        }
    }

    /// The leftmost button morphs across three states:
    /// - Not debugging: green Play, runs the prompt sheet (onPlay).
    /// - Debugging + paused: prominent green Continue (▶︎), resumes execution.
    /// - Debugging + running: dimmed Play (no-op), helps signal "in flight".
    /// Mirrors VS Code / Xcode where a single button is the primary action
    /// across session lifecycle states.
    private var primaryButton: some View {
        BurinIconButton(title: primaryHelp, systemImage: primaryIcon, help: primaryHelp,
                        tint: primaryTint, action: primaryAction)
        .disabled(!primaryEnabled)
    }

    private var primaryIcon: String {
        if !debugManager.isDebugging { return canPlay ? "play.fill" : "play" }
        return "play.fill"  // Continue
    }

    private var primaryTint: Color {
        if debugManager.canInspectSelectedThread { return BurinColors.success }
        if debugManager.isDebugging { return .secondary }
        return canPlay ? BurinColors.success : .secondary
    }

    private var primaryEnabled: Bool {
        if debugManager.canInspectSelectedThread { return true }
        if debugManager.isDebugging { return false }
        return canPlay
    }

    private var primaryHelp: String {
        if debugManager.canInspectSelectedThread {
            return HarnDebugThreadPresenter.controlHelp(
                for: .continueExecution,
                selectedThread: debugManager.selectedThread,
                fallback: L10n.withShortcut(L10n.Debug.continueExecution, for: .debugContinue)
            )
        }
        if debugManager.isDebugging { return String(localized: "Running…") }
        return canPlay ? String(localized: "Debug the current file") : String(localized: "Open a file with a supported debugger")
    }

    private var pauseHelp: String {
        let fallback = debugManager.isPaused ? String(localized: "Already paused") : L10n.withShortcut(L10n.Debug.pause, for: .debugPause)
        return HarnDebugThreadPresenter.controlHelp(
            for: .pause,
            selectedThread: debugManager.selectedThread,
            fallback: fallback
        )
    }

    private func primaryAction() {
        if debugManager.canInspectSelectedThread {
            Task { await debugManager.continueExecution() }
        } else if !debugManager.isDebugging {
            onPlay()
        }
    }

    /// Compact rerun affordance. Reuses the saved prompt verbatim — no
    /// modal — so a tight edit-rerun loop (tweak script → ⌥-click play)
    /// doesn't keep re-typing the same task. Tooltip surfaces a snippet
    /// of the prompt so the user knows what's about to run.
    private var rerunButton: some View {
        BurinIconButton(title: String(localized: "Rerun last debug prompt"), systemImage: "arrow.clockwise.circle",
                        help: String(localized: "Rerun with last prompt: \(debugManager.lastDebugPrompt.prefix(80))"), action: onRerun)
    }

    private func controlButton(
        systemName: String,
        help: String,
        enabled: Bool,
        tint: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        BurinIconButton(title: help, systemImage: systemName, help: help, tint: tint, action: action)
        .disabled(!enabled)
    }

    private var statusText: some View {
        HStack(spacing: 6) {
            if debugManager.isDebugging {
                Circle()
                    .fill(debugManager.isPaused ? BurinColors.warning : BurinColors.success)
                    .frame(width: 7, height: 7)
            }
            if debugManager.isUnresponsive {
                Text(DebugManager.unresponsiveMessage)
                    .foregroundStyle(BurinColors.warning)
                    .font(.burin(BurinFontSize.body))
                    .lineLimit(1)
                    .help(DebugManager.unresponsiveMessage)
            } else if debugManager.isDebugging && !debugManager.isPaused && !debugManager.lastHostCallActivity.isEmpty {
                // Show active host_call operation with a pulsing indicator
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(debugManager.lastHostCallActivity)
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                Text(debugManager.statusMessage.isEmpty
                     ? (debugManager.isDebugging ? String(localized: "Running") : String(localized: "Ready"))
                     : debugManager.statusMessage)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    /// While the pane is on screen its own header names it, so the run bar
    /// keeps only an icon that hides it; the label returns once it is hidden.
    private var sessionsButton: some View {
        Button {
            showSessionPane = !isSessionPaneVisible
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.3.group")
                    .font(.burin(BurinFontSize.body))
                if !isSessionPaneVisible {
                    Text(L10n.AgentSessions.title)
                        .font(.burin(BurinFontSize.body))
                        .lineLimit(1)
                }
                if sessionRegistry.liveCount > 0 {
                    Text("\(sessionRegistry.liveCount)")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.25), in: Capsule())
                }
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(isSessionPaneVisible ? L10n.AgentSessions.hideHelp : L10n.AgentSessions.showHelp)
        .accessibilityLabel(isSessionPaneVisible ? L10n.AgentSessions.hideHelp : L10n.AgentSessions.showHelp)
    }

    private var divider: some View {
        Divider().frame(height: 18).opacity(0.4)
    }
}
