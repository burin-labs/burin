//
//  PTYTerminalView.swift
//  burin
//
//  NSViewRepresentable wrapper around SwiftTerm's LocalProcessTerminalView
//  providing a real PTY-based terminal with full interactive support.
//

import Foundation
import AppKit
import SwiftUI
import SwiftTerm
import BurinCore

// MARK: - Container view that blocks window dragging

/// Wraps the terminal view and prevents mouse events from moving the window.
final class TerminalContainerView: NSView {
    private weak var terminalAwaitingLayout: NSView?
    private var pendingProcessStart: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    /// Starts the terminal only after Auto Layout has assigned it a usable size.
    ///
    /// SwiftTerm creates a zero-frame terminal at its default 80-column size. If
    /// zsh starts before the first layout, its startup `PROMPT_SP` erase sequence
    /// can race the subsequent resize and leave the normally self-erasing `%`
    /// marker in scrollback.
    func startProcessWhenLaidOut(in terminal: NSView, _ start: @escaping () -> Void) {
        terminalAwaitingLayout = terminal
        pendingProcessStart = start
        startProcessIfReady()
    }

    override func layout() {
        super.layout()
        startProcessIfReady()
    }

    private func startProcessIfReady() {
        guard let terminal = terminalAwaitingLayout,
              terminal.bounds.width > 0,
              terminal.bounds.height > 0,
              let start = pendingProcessStart else {
            return
        }

        pendingProcessStart = nil
        terminalAwaitingLayout = nil
        start()
    }

    override func mouseDown(with event: NSEvent) {
        if let terminal = subviews.first {
            window?.makeFirstResponder(terminal)
            terminal.mouseDown(with: event)
        }
    }
}

// MARK: - PTYTerminalViewRepresentable

struct PTYTerminalViewRepresentable: NSViewRepresentable {
    let workingDirectory: String
    let shell: String
    var initialCommand: String?
    var environmentOverrides: [String: String] = [:]
    var isDarkTheme: Bool = true
    let onTitleChange: (@MainActor (String) -> Void)?
    let onProcessTerminated: (@MainActor (Int32?) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTitleChange: onTitleChange,
            onProcessTerminated: onProcessTerminated
        )
    }

    func makeNSView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView(frame: .zero)

        let tv = LocalProcessTerminalView(frame: .zero)
        tv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(tv)

        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: container.topAnchor),
            tv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            tv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        context.coordinator.terminalView = tv
        tv.processDelegate = context.coordinator

        // Set terminal colors based on app theme
        applyTerminalColors(tv, isDark: isDarkTheme)

        // Font: prefer Nerd Font for powerline/devicon glyphs, fall back gracefully
        let fontSize = CGFloat(13 + UserDefaults.standard.integer(forKey: "fontSizeAdjustment"))
        let fontFamily = UserDefaults.standard.string(forKey: "editorFontFamily") ?? "Menlo"
        let resolvedFamily = (fontFamily == "System Monospaced") ? "Menlo" : fontFamily

        // If user hasn't explicitly chosen a font, try Nerd Font first for terminal
        if fontFamily == "Menlo" || fontFamily == "System Monospaced" {
            tv.font = FontManager.shared.terminalFont(size: fontSize)
        } else {
            tv.font = NSFont(name: resolvedFamily, size: fontSize)
                ?? FontManager.shared.terminalFont(size: fontSize)
        }

        // Start the shell only after SwiftUI has given the terminal its real
        // dimensions. This keeps the PTY and SwiftTerm emulator at one width
        // throughout zsh's initial prompt erase sequence.
        let shellName = (shell as NSString).lastPathComponent
        let environment = TerminalProcessEnvironment.build(
            inherited: ProcessInfo.processInfo.environment,
            overrides: environmentOverrides,
            isDarkTheme: isDarkTheme
        )
        let environmentEntries = TerminalProcessEnvironment.entries(environment)
        let command = initialCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        container.startProcessWhenLaidOut(in: tv) { [weak tv] in
            guard let tv else { return }
            tv.startProcess(
                executable: shell,
                args: ["-l"],
                environment: environmentEntries,
                execName: "-\(shellName)",
                currentDirectory: workingDirectory
            )

            if let command, !command.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak tv] in
                    tv?.send(txt: command.hasSuffix("\n") ? command : command + "\n")
                }
            }
        }

        // Make terminal first responder once it's in the window
        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
        }

        return container
    }

    func updateNSView(_ container: TerminalContainerView, context: Context) {
        if let tv = context.coordinator.terminalView {
            applyTerminalColors(tv, isDark: isDarkTheme)
        }
    }

    private func applyTerminalColors(_ tv: LocalProcessTerminalView, isDark: Bool) {
        // The terminal theme preference pins light/dark independently of the
        // app-wide scheme, so resolve the pack in the scheme the user asked for.
        let scheme: BurinResolvedColorScheme = isDark ? .dark : .light
        tv.nativeBackgroundColor = BurinColors.AppKit.background(scheme)
        tv.nativeForegroundColor = BurinColors.AppKit.text(scheme)
        // Programs pick colors for an assumed background. A powerline prompt's
        // default-foreground-on-black segment is dark on dark in light mode, so
        // hold every cell to WCAG AA contrast against its own background.
        tv.minimumContrastRatio = 4.5
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        weak var terminalView: LocalProcessTerminalView?
        private let onTitleChange: (@MainActor (String) -> Void)?
        private let onProcessTerminated: (@MainActor (Int32?) -> Void)?

        init(
            onTitleChange: (@MainActor (String) -> Void)?,
            onProcessTerminated: (@MainActor (Int32?) -> Void)?
        ) {
            self.onTitleChange = onTitleChange
            self.onProcessTerminated = onProcessTerminated
        }

        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
            guard let onTitleChange else { return }
            Task { @MainActor in onTitleChange(title) }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func processTerminated(source: TerminalView, exitCode: Int32?) {
            guard let onProcessTerminated else { return }
            Task { @MainActor in onProcessTerminated(exitCode) }
        }
    }
}

// MARK: - Environment

enum TerminalProcessEnvironment {
    static func build(
        inherited: [String: String],
        overrides: [String: String],
        isDarkTheme: Bool
    ) -> [String: String] {
        var env = inherited
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["COLORFGBG"] = isDarkTheme ? "15;0" : "0;15"
        env.merge(overrides) { _, new in new }
        env.removeValue(forKey: "TERM_PROGRAM")
        env.removeValue(forKey: "TERM_PROGRAM_VERSION")
        return env
    }

    static func entries(_ environment: [String: String]) -> [String] {
        environment.map { "\($0.key)=\($0.value)" }.sorted()
    }
}
