//
//  TerminalPaneView.swift
//  burin
//
//  Bottom pane: multi-tab PTY-based terminal with split view support.
//  Uses SwiftTerm's LocalProcessTerminalView for real interactive terminals.
//

import SwiftUI
import BurinCore

// MARK: - TerminalSession

/// Represents a single terminal tab backed by a PTY shell process.
@MainActor
class TerminalSession: ObservableObject, Identifiable {
    let id = UUID()
    @Published var name: String
    @Published var isAlive: Bool = true
    @Published var isRenaming: Bool = false
    @Published var workingDirectory: String
    @Published var launchNonce = UUID()
    let initialCommand: String?
    let environment: [String: String]
    let shellPath: String

    init(
        name: String,
        workingDirectory: String,
        shellPath: String? = nil,
        initialCommand: String? = nil,
        environment: [String: String] = [:]
    ) {
        self.name = name
        self.workingDirectory = workingDirectory
        self.initialCommand = initialCommand
        self.environment = environment
        self.shellPath = shellPath ?? ShellPathResolver.preferredShell()
    }

    func relaunch() {
        isAlive = true
        launchNonce = UUID()
    }
}

// MARK: - SplitMode

enum SplitMode: String, CaseIterable {
    case single
    case horizontal
    case vertical
}

// MARK: - TerminalTabManager

@MainActor
class TerminalTabManager: ObservableObject {
    @Published var sessions: [TerminalSession]
    @Published var activeSessionId: UUID?
    @Published var splitMode: SplitMode = .single
    @Published var splitSessionId: UUID?

    static let availableShells = ShellPathResolver.availableShells()

    private var defaultWorkingDirectory: String

    var defaultShell: String {
        get { ShellPathResolver.preferredShell() }
        set { UserDefaults.standard.set(newValue, forKey: ShellPathResolver.userDefaultsKey) }
    }

    init(workingDirectory: String = NSHomeDirectory()) {
        self.defaultWorkingDirectory = workingDirectory
        let initial = TerminalSession(
            name: String(localized: "Terminal \(1)"),
            workingDirectory: workingDirectory
        )
        self.sessions = [initial]
        self.activeSessionId = initial.id
    }

    func updateDefaultWorkingDirectory(_ dir: String) {
        let previousDefault = defaultWorkingDirectory
        defaultWorkingDirectory = dir

        for session in sessions where session.workingDirectory == previousDefault {
            session.workingDirectory = dir
        }
    }

    func addSession() {
        let index = sessions.count + 1
        let session = TerminalSession(
            name: String(localized: "Terminal \(index)"),
            workingDirectory: defaultWorkingDirectory
        )
        sessions.append(session)
        activeSessionId = session.id
    }

    func launch(_ request: TerminalLaunchRequest) {
        let session = TerminalSession(
            name: request.title,
            workingDirectory: request.workingDirectory,
            initialCommand: request.command,
            environment: request.environment
        )
        sessions.append(session)
        activeSessionId = session.id
    }

    func removeSession(id: UUID) {
        sessions.removeAll { $0.id == id }
        if activeSessionId == id {
            activeSessionId = sessions.first?.id
        }
        if splitSessionId == id {
            splitSessionId = nil
            splitMode = .single
        }
        if sessions.isEmpty {
            addSession()
        }
    }

    func setActiveSession(id: UUID) {
        activeSessionId = id
    }
}

// MARK: - SingleTerminalView

/// Hosts a single PTY terminal backed by SwiftTerm's LocalProcessTerminalView.
struct SingleTerminalView: View {
    @ObservedObject var session: TerminalSession
    @Environment(\.colorScheme) private var colorScheme

    private var isDarkTerminal: Bool {
        let pref = UserDefaults.standard.string(forKey: "burin_terminalTheme") ?? "followEditor"
        switch pref {
        case "alwaysDark": return true
        case "alwaysLight": return false
        default: return colorScheme == .dark
        }
    }

    /// The editor's font and size. Until someone picks a font, one with the
    /// symbols that shell prompts draw comes first.
    private var font: NSFont {
        let size = BurinZoom.shared.size(BurinFontSize.code, .editor)
        let family = UserDefaults.standard.string(forKey: "editorFontFamily") ?? "Menlo"
        let chosen = ["Menlo", "System Monospaced"].contains(family) ? nil : NSFont(name: family, size: size)
        return chosen ?? FontManager.shared.terminalFont(size: size)
    }

    var body: some View {
        PTYTerminalViewRepresentable(
            workingDirectory: session.workingDirectory,
            shell: session.shellPath,
            initialCommand: session.initialCommand,
            environmentOverrides: session.environment,
            isDarkTheme: isDarkTerminal,
            font: font,
            onTitleChange: { title in
                Task { @MainActor in
                    session.name = title
                }
            },
            onProcessTerminated: { _ in
                Task { @MainActor in
                    session.isAlive = false
                }
            }
        )
        .id("\(session.id.uuidString):\(session.workingDirectory):\(session.launchNonce.uuidString)")
    }
}

// MARK: - TerminalPaneView

struct TerminalPaneView: View {
    var projectRoot: String?
    @ObservedObject var tabManager: TerminalTabManager

    init(projectRoot: String? = nil, tabManager: TerminalTabManager) {
        self.projectRoot = projectRoot
        self.tabManager = tabManager
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab bar
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(tabManager.sessions) { session in
                            terminalTab(for: session)
                        }
                    }
                }
                .horizontalStripScroll()

                Spacer()

                // Controls
                HStack(spacing: 4) {
                    // Split toggle
                    Menu {
                        Button {
                            tabManager.splitMode = .single
                            tabManager.splitSessionId = nil
                        } label: {
                            Label(L10n.Terminal.splitSingle, systemImage: "rectangle")
                        }
                        Button {
                            enableSplit(.horizontal)
                        } label: {
                            Label(L10n.Terminal.splitHorizontal, systemImage: "rectangle.split.1x2")
                        }
                        Button {
                            enableSplit(.vertical)
                        } label: {
                            Label(L10n.Terminal.splitVertical, systemImage: "rectangle.split.2x1")
                        }
                    } label: {
                        Image(systemName: splitIconName)
                            .chromeIcon()
                    }
                    .chromeIconMenu()
                    .plainButtonHover()
                    .help(L10n.Terminal.splitTerminal)
                    .accessibilityLabel(L10n.Terminal.splitTerminal)

                    // Add tab button with hover tint
                    AddTabButton {
                        tabManager.addSession()
                    }
                }
                .padding(.trailing, 6)
            }
            .background(BurinColors.surfaceChrome)
            .borderBottom()

            // Terminal content
            terminalContent
        }
        .onAppear {
            updateProjectRoot()
        }
        .onChange(of: projectRoot) { _, newRoot in
            updateProjectRoot(newRoot)
        }
    }

    private func updateProjectRoot(_ root: String? = nil) {
        let root = root ?? projectRoot
        if let root, !root.isEmpty {
            tabManager.updateDefaultWorkingDirectory(root)
        }
    }

    // MARK: - Tab view

    @ViewBuilder
    private func terminalTab(for session: TerminalSession) -> some View {
        let isActive = session.id == tabManager.activeSessionId

        HStack(spacing: 6) {
            Image(systemName: "terminal.fill")
                .font(.burin(BurinFontSize.label))

            if session.isRenaming {
                // Inline rename field
                RenameField(text: Binding(
                    get: { session.name },
                    set: { session.name = $0 }
                ), onCommit: {
                    session.isRenaming = false
                })
                .frame(maxWidth: 120)
            } else {
                Text(session.name)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .lineLimit(1)
            }

            if !session.isAlive {
                Image(systemName: "exclamationmark.circle")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .help("Terminal process exited")
            }

            if tabManager.sessions.count > 1 {
                BurinIconButton(title: L10n.Terminal.closeTab, systemImage: "xmark",
                                help: "Close this terminal tab") {
                    tabManager.removeSession(id: session.id)
                }
            }

            if !session.isAlive {
                BurinIconButton(title: "Relaunch terminal", systemImage: "arrow.clockwise",
                                help: "Start a fresh shell in this terminal tab", tint: BurinColors.accent) {
                    session.relaunch()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isActive ? BurinColors.accentSubtle : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            tabManager.setActiveSession(id: session.id)
        }
        .onMiddleClick {
            tabManager.removeSession(id: session.id)
        }
        .contextMenu {
            Button(L10n.Terminal.rename) {
                session.isRenaming = true
            }
            if !session.isAlive {
                Button("Relaunch") {
                    session.relaunch()
                }
            }
            Divider()
            Button(L10n.Terminal.close) {
                tabManager.removeSession(id: session.id)
            }
        }
    }

    // MARK: - Terminal content (single or split)
    //
    // IMPORTANT: All terminal sessions are kept alive in a ZStack.
    // Only the active tab is shown — inactive tabs are hidden but their
    // PTY processes and SwiftTerm views remain in memory.
    // This prevents terminal content from being lost when switching tabs.

    @ViewBuilder
    private var terminalContent: some View {
        ZStack {
            ForEach(tabManager.sessions) { session in
                let isActive = session.id == tabManager.activeSessionId
                let isSplit = session.id == tabManager.splitSessionId

                if isActive {
                    switch tabManager.splitMode {
                    case .single:
                        SingleTerminalView(session: session)
                    case .horizontal:
                        if let splitSession = tabManager.sessions.first(where: { $0.id == tabManager.splitSessionId }) {
                            VStack(spacing: 1) {
                                SingleTerminalView(session: session)
                                Divider()
                                SingleTerminalView(session: splitSession)
                            }
                        } else {
                            SingleTerminalView(session: session)
                        }
                    case .vertical:
                        if let splitSession = tabManager.sessions.first(where: { $0.id == tabManager.splitSessionId }) {
                            HStack(spacing: 1) {
                                SingleTerminalView(session: session)
                                Divider()
                                SingleTerminalView(session: splitSession)
                            }
                        } else {
                            SingleTerminalView(session: session)
                        }
                    }
                } else if !isSplit {
                    // Keep inactive tabs alive but hidden
                    SingleTerminalView(session: session)
                        .frame(width: 0, height: 0)
                        .clipped()
                        .allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: - Helpers

    private var splitIconName: String {
        switch tabManager.splitMode {
        case .single: return "rectangle"
        case .horizontal: return "rectangle.split.1x2"
        case .vertical: return "rectangle.split.2x1"
        }
    }

    private func enableSplit(_ mode: SplitMode) {
        tabManager.splitMode = mode
        if tabManager.splitSessionId == nil {
            if tabManager.sessions.count < 2 {
                tabManager.addSession()
            }
            tabManager.splitSessionId = tabManager.sessions.first(where: { $0.id != tabManager.activeSessionId })?.id
        }
    }
}

// MARK: - Add Tab Button (with hover tint)

struct AddTabButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.burin(BurinFontSize.body))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                        .fill(isHovered ? BurinColors.border : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(L10n.Terminal.newTab) (\u{2318}\u{21E7}T)")
        .accessibilityLabel(L10n.Terminal.newTab)
        .accessibilityHint("Open another terminal tab")
    }
}

// MARK: - Inline Rename Field

struct RenameField: View {
    @Binding var text: String
    let onCommit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(L10n.Terminal.namePlaceholder, text: $text)
            .textFieldStyle(.plain)
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .focused($isFocused)
            .onSubmit { onCommit() }
            .onAppear { isFocused = true }
            .onExitCommand { onCommit() }
    }
}

#Preview {
    TerminalPaneView(tabManager: TerminalTabManager())
}
