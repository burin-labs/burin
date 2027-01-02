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

// MARK: - TerminalSession

/// A terminal tab: its shell, and the view that shows it.
///
/// The tab keeps both, so a command goes on while the panel is hidden or shows
/// something else, until the tab or its window closes.
@MainActor
final class TerminalSession: ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    @Published var name: String
    @Published private(set) var isAlive = true
    @Published var isRenaming = false
    private(set) var workingDirectory: String
    let initialCommand: String?
    let environment: [String: String]
    let shellPath = ShellPathResolver.preferredShell()
    private var currentTerminal: ShellTerminalView?

    init(
        name: String,
        workingDirectory: String,
        initialCommand: String? = nil,
        environment: [String: String] = [:]
    ) {
        self.name = name
        self.workingDirectory = workingDirectory
        self.initialCommand = initialCommand
        self.environment = environment
    }

    /// Made when the tab first shows.
    var terminal: ShellTerminalView {
        if let currentTerminal { return currentTerminal }
        let terminal = ShellTerminalView(frame: .zero)
        terminal.processDelegate = self
        _ = ShellTerminalView.keyPresses
        currentTerminal = terminal
        return terminal
    }

    /// Nothing is lost when this tab gets a new shell.
    var isUnused: Bool { initialCommand == nil && currentTerminal?.hasInput != true }

    func relaunch(in directory: String? = nil) {
        end()
        workingDirectory = directory ?? workingDirectory
        isAlive = true
    }

    /// Hangs up, as a closed terminal does: the shell ends and tells its jobs.
    /// SwiftUI can keep the view for a while, so letting go is not enough.
    func end() {
        guard let terminal = currentTerminal else { return }
        currentTerminal = nil
        terminal.processDelegate = nil
        // Zero once the shell has exited, when its number may be another program's.
        let shell = terminal.process.shellPid
        if shell > 0 { kill(shell, SIGHUP) }
    }

    /// The shell starts once, and the command is sent once.
    func startShell(isDarkTheme: Bool) {
        guard !terminal.hasStarted else { return }
        terminal.hasStarted = true
        let environment = TerminalProcessEnvironment.build(
            inherited: ProcessInfo.processInfo.environment,
            overrides: self.environment,
            isDarkTheme: isDarkTheme
        )
        terminal.startProcess(
            executable: shellPath,
            args: ["-l"],
            environment: TerminalProcessEnvironment.entries(environment),
            execName: "-\((shellPath as NSString).lastPathComponent)",
            currentDirectory: workingDirectory
        )
        guard let command = initialCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak terminal] in
            terminal?.send(txt: command + "\n")
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { name = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { isAlive = false }
}

// MARK: - ShellTerminalView

/// A terminal that remembers whether its shell was started and used.
final class ShellTerminalView: LocalProcessTerminalView {
    var hasStarted = false
    private(set) var hasInput = false

    /// Once the view is where it belongs.
    func takeKeyboard() {
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(self) }
    }

    /// Notes each key that reaches a terminal. Its `keyDown` can't be overridden
    /// here, and text alone would miss the arrow that brings a command back.
    fileprivate static let keyPresses = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if !event.modifierFlags.contains(.command) {
            (event.window?.firstResponder as? ShellTerminalView)?.hasInput = true
        }
        return event
    }

    override func paste(_ sender: Any) {
        hasInput = true
        super.paste(sender)
    }
}

// MARK: - Container view that blocks window dragging

/// The place a terminal shows in, and keeps its clicks from moving the window.
final class TerminalContainerView: NSView {
    private var terminal: ShellTerminalView?
    private var didLayOut: () -> Void = {}

    override var mouseDownCanMoveWindow: Bool { false }

    /// The one in front gets the keyboard when it is shown, and so does one
    /// that replaces a terminal with the keyboard.
    func show(_ terminal: ShellTerminalView, isInFront: Bool = true, didLayOut: @escaping () -> Void) {
        self.didLayOut = didLayOut
        guard terminal.superview !== self else { return }
        let takesKeyboard = isInFront || (self.terminal.map { window?.firstResponder === $0 } ?? false)
        if let old = self.terminal, old.superview === self { old.removeFromSuperview() }
        self.terminal = terminal
        addSubview(terminal)
        needsLayout = true
        if takesKeyboard { terminal.takeKeyboard() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    /// The terminal keeps its size until there is a usable one: at no width its
    /// text would wrap at every letter. A shell started before that leaves the
    /// `%` of zsh's first prompt in view.
    override func layout() {
        super.layout()
        guard let terminal, terminal.superview === self, !bounds.isEmpty else { return }
        terminal.frame = bounds
        didLayOut()
    }

    override func mouseDown(with event: NSEvent) {
        if let terminal {
            window?.makeFirstResponder(terminal)
            terminal.mouseDown(with: event)
        }
    }
}

// MARK: - PTYTerminalViewRepresentable

/// Shows the terminal a session keeps.
struct PTYTerminalViewRepresentable: NSViewRepresentable {
    let session: TerminalSession
    /// Another one after a relaunch.
    let terminal: ShellTerminalView
    let isInFront: Bool
    let isDarkTheme: Bool
    let font: NSFont

    func makeNSView(context: Context) -> TerminalContainerView { TerminalContainerView(frame: .zero) }

    func updateNSView(_ container: TerminalContainerView, context: Context) {
        applyTerminalColors(terminal, isDark: isDarkTheme)
        if terminal.font != font { Self.change(terminal, to: font) }
        container.show(terminal, isInFront: isInFront) { [weak session, isDarkTheme] in
            session?.startShell(isDarkTheme: isDarkTheme)
        }
    }

    /// Lines wrap again at the new size. Someone reading back stays where they
    /// were, and someone at the prompt stays at the prompt.
    static func change(_ tv: TerminalView, to font: NSFont) {
        let place = tv.canScroll ? tv.scrollPosition : 1
        tv.font = font
        tv.scroll(toPosition: place)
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
