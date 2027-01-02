//
//  CommandPaletteSupport.swift
//  burin
//
//  Shared command-palette models and ranking helpers.
//

import SwiftUI
import AppKit
import BurinCore
import os

private let commandPaletteLogger = Logger(subsystem: "com.burin.code", category: "CommandPalette")

private func defaultShortcut(_ action: KeybindingAction) -> String? {
    KeybindingsManager.defaultBinding(for: action)?.displayString
}

// MARK: - Palette Mode

enum PaletteMode {
    case files
    case actions
}

// MARK: - Palette Action

struct PaletteAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    let shortcut: String?
    let notification: Notification.Name
    var persona: PersonaManifest?

    /// A command the shortcut catalog already names.
    ///
    /// The title is not a parameter: it comes from `CommandLabel`, the same
    /// table the menu bar, the Settings keybinding list, and the help center
    /// read, so the palette cannot fork a command's name (#6365). `group` is
    /// the palette's own prefix convention (`Git: Commit`) and is the only
    /// wording this surface still owns.
    ///
    /// Palette entries with no catalog counterpart — anything the app offers
    /// only here — keep an explicit title through the memberwise initializer.
    static func catalogued(
        id: String,
        icon: String,
        shortcut: String?,
        notification: Notification.Name,
        group: String? = nil
    ) -> PaletteAction {
        let name = CommandLabel.name(notification) ?? notification.rawValue
        return PaletteAction(
            id: id,
            title: group.map { "\($0): \(name)" } ?? name,
            icon: icon,
            shortcut: shortcut,
            notification: notification
        )
    }

    static let allActions: [PaletteAction] = [
        PaletteAction(
            id: "openHome",
            title: "Open Burin Home",
            icon: "house.fill",
            shortcut: nil,
            notification: .openHomeDashboard
        ),
        PaletteAction.catalogued(id: "toggleTerminal", icon: "terminal", shortcut: defaultShortcut(.toggleTerminal), notification: .toggleTerminal),
        PaletteAction.catalogued(id: "toggleFileSidebar", icon: "sidebar.left", shortcut: "\u{2303}\u{2318}S", notification: .toggleFileSidebar),
        PaletteAction.catalogued(id: "toggleSidebar", icon: "sidebar.right", shortcut: "\u{2318}B", notification: .toggleSidebar),
        PaletteAction.catalogued(id: "newFile", icon: "doc.badge.plus", shortcut: "\u{2318}N", notification: .newFile),
        PaletteAction.catalogued(id: "saveFile", icon: "square.and.arrow.down", shortcut: defaultShortcut(.save), notification: .saveFile),
        PaletteAction.catalogued(id: "saveAll", icon: "square.and.arrow.down.on.square", shortcut: "\u{21E7}\u{2318}S", notification: .saveAllFiles),
        PaletteAction.catalogued(id: "openSettings", icon: "gear", shortcut: defaultShortcut(.settings), notification: .openSettings),
        PaletteAction.catalogued(id: "openFolder", icon: "folder.badge.plus", shortcut: defaultShortcut(.openFolder), notification: .openFolder),
        PaletteAction(id: "addRoot", title: L10n.Worktrees.addWorkspaceRoot, icon: "folder.badge.plus", shortcut: nil, notification: .addRootToWorkspace),
        PaletteAction(id: "composeDayPlan", title: "Compose Day Plan", icon: "calendar.badge.clock", shortcut: nil, notification: .composeDayPlan),
        PaletteAction(id: "reanchorWorkspace", title: L10n.Worktrees.reanchorWorkspace, icon: "scope", shortcut: nil, notification: .reanchorWorkspace),
        PaletteAction(id: "openRepoWithHandoff", title: "Hand off Task to New Window...", icon: "macwindow.badge.plus", shortcut: nil, notification: .openRepoWithHandoff),
        PaletteAction.catalogued(id: "focusAIChat", icon: "bubble.left.and.bubble.right", shortcut: defaultShortcut(.focusAIChat), notification: .focusAIChat),
        PaletteAction(id: "quickSteer", title: "Quick Steer...", icon: "bolt.horizontal.circle", shortcut: "\u{2325}\u{2318}K", notification: .quickSteerCommand),
        PaletteAction.catalogued(id: "sendSelectionToAI", icon: "arrow.right.circle", shortcut: defaultShortcut(.sendSelectionToAI), notification: .sendSelectionToAI),
        PaletteAction.catalogued(id: "inlineAIEdit", icon: "pencil.and.outline", shortcut: defaultShortcut(.inlineAIEdit), notification: .inlineAIEdit),
        PaletteAction(id: "loadSkill", title: "\(L10n.CommandPalette.loadSkillTitle)…", icon: "sparkles", shortcut: nil, notification: .loadSkillFromPalette),
        PaletteAction(id: "captureHarnHypothesis", title: "Capture hypothesis", icon: "lightbulb", shortcut: nil, notification: .captureHumanHypothesis),
        PaletteAction(
            id: "probeTypecheckSelection",
            title: "Probe Typecheck Selection",
            icon: "checkmark.seal",
            shortcut: nil,
            notification: .probeTypecheckSelection
        ),
        PaletteAction(id: "rememberThis", title: "AI: Remember This…", icon: "brain.head.profile", shortcut: nil, notification: .openAgentContextWorkbench),
        PaletteAction(id: "agentContext", title: "AI: Agent Context Workbench", icon: "list.bullet.rectangle", shortcut: nil, notification: .openAgentContextWorkbench),
        PaletteAction(id: "cycleOutputStyle", title: "AI: Cycle Output Style", icon: "text.quote", shortcut: "⌥⌘Y", notification: .cycleOutputStyle),
        PaletteAction(id: "addHook", title: "Add Hook…", icon: "bolt.badge.clock", shortcut: nil, notification: .addHook),
        PaletteAction.catalogued(id: "findInFile", icon: "magnifyingglass", shortcut: "\u{2318}F", notification: .findInFile),
        PaletteAction.catalogued(id: "goToLine", icon: "arrow.right.to.line", shortcut: "\u{2303}G", notification: .goToLine),
        PaletteAction.catalogued(id: "symbolSearch", icon: "number", shortcut: "\u{2318}T", notification: .symbolSearch),
        PaletteAction.catalogued(id: "gitCommit", icon: "arrow.triangle.branch", shortcut: "\u{21E7}\u{2318}C", notification: .gitCommit, group: "Git"),
        PaletteAction.catalogued(id: "gitPush", icon: "arrow.up.circle", shortcut: "\u{21E7}\u{2318}U", notification: .gitPush, group: "Git"),
        PaletteAction(id: "gitPull", title: "Git: Pull", icon: "arrow.down.circle", shortcut: nil, notification: .gitPull),
        PaletteAction.catalogued(id: "toggleDiffView", icon: "doc.on.doc", shortcut: "\u{21E7}\u{2318}D", notification: .toggleDiffView),
        PaletteAction.catalogued(id: "toggleBlame", icon: "person.text.rectangle", shortcut: "\u{2325}\u{2318}B", notification: .toggleBlame),
        PaletteAction.catalogued(id: "splitEditorRight", icon: "rectangle.split.2x1", shortcut: "\u{2318}\\", notification: .splitEditorRight),
        PaletteAction.catalogued(id: "splitEditorDown", icon: "rectangle.split.1x2", shortcut: "\u{21E7}\u{2318}\\", notification: .splitEditorDown),
        PaletteAction.catalogued(id: "navigateBack", icon: "chevron.left", shortcut: "\u{2303}-", notification: .navigateBack),
        PaletteAction.catalogued(id: "navigateForward", icon: "chevron.right", shortcut: "\u{2303}\u{21E7}-", notification: .navigateForward),
        PaletteAction.catalogued(id: "previousTab", icon: "arrow.left.square", shortcut: defaultShortcut(.previousTab), notification: .previousTab),
        PaletteAction.catalogued(id: "nextTab", icon: "arrow.right.square", shortcut: defaultShortcut(.nextTab), notification: .nextTab),
        PaletteAction.catalogued(id: "runSelectedConfiguration", icon: "play.fill", shortcut: "\u{2318}R", notification: .runSelectedConfiguration),
        PaletteAction(id: "editRunConfigurations", title: "Run: Edit Configurations", icon: "slider.horizontal.3", shortcut: nil, notification: .editRunConfigurations),
        PaletteAction.catalogued(id: "runBuild", icon: "hammer", shortcut: defaultShortcut(.runLastBuild), notification: .runLastBuildCommand),
        PaletteAction.catalogued(id: "debugContinue", icon: "play.fill", shortcut: defaultShortcut(.debugContinue), notification: .debugContinue),
        PaletteAction.catalogued(id: "debugPause", icon: "pause.fill", shortcut: defaultShortcut(.debugPause), notification: .debugPause),
        PaletteAction.catalogued(id: "debugStepOver", icon: "arrow.right", shortcut: defaultShortcut(.debugStepOver), notification: .debugStepOver),
        PaletteAction.catalogued(id: "debugStepIn", icon: "arrow.down.right", shortcut: defaultShortcut(.debugStepIn), notification: .debugStepIn),
        PaletteAction.catalogued(id: "debugStepOut", icon: "arrow.up.right", shortcut: defaultShortcut(.debugStepOut), notification: .debugStepOut),
        PaletteAction.catalogued(id: "debugStop", icon: "stop.fill", shortcut: defaultShortcut(.debugStop), notification: .debugStop),
        PaletteAction.catalogued(id: "closeTab", icon: "xmark.square", shortcut: defaultShortcut(.closeTab), notification: .closeTab),
        PaletteAction(id: "restartCurrentLSP", title: "LSP: Restart Current Language Server", icon: "arrow.clockwise.circle", shortcut: defaultShortcut(.restartLSP), notification: .restartCurrentLSP),
        PaletteAction(id: "restartAllLSP", title: "LSP: Restart All Language Servers", icon: "arrow.clockwise.circle.fill", shortcut: nil, notification: .restartAllLSP),
        PaletteAction(id: "showLSPStatus", title: "LSP: Show Language Server Status", icon: "server.rack", shortcut: nil, notification: .showLSPStatus),
        PaletteAction.catalogued(id: "projectDiff", icon: "arrow.triangle.branch", shortcut: "\u{2325}\u{21E7}\u{2318}D", notification: .projectDiff, group: "Git"),
        PaletteAction(id: "extensionBrowser", title: "Extensions: Browse Extensions", icon: "puzzlepiece.extension", shortcut: nil, notification: .extensionBrowser),
        PaletteAction(id: "reviewBranch", title: "Git: Review Branch", icon: "eye.circle", shortcut: nil, notification: .reviewBranch),
        PaletteAction(id: "pairReview", title: "AI: Pair Review Working Changes", icon: "person.2.circle", shortcut: nil, notification: .pairReview)
    ]

    /// The key to show: the person's own when Settings can remap the command.
    @MainActor
    func currentShortcut(in keybindings: KeybindingsManager = .shared) -> String? {
        // An agent's entry borrows the chat's notification, not its key.
        guard persona == nil, let command = KeybindingAction.behindMenuItem(notification) else { return shortcut }
        return keybindings.binding(for: command)?.displayString
    }

    var debugCommand: DebugCommand? {
        guard case .debugger(let command) = KeybindingAction.behindMenuItem(notification)?.route else { return nil }
        return command
    }

    @MainActor
    static func availableCommands(in debugger: DebugManager = .shared) -> Set<Notification.Name> {
        Set(allActions.filter { action in
            action.debugCommand?.isAvailable(in: debugger) ?? MenuCommand.isTaken(action.notification)
        }.map(\.notification))
    }
}

func buildCommandPaletteActions(
    extensionCommands: [ContributionCommand] = [],
    agentManifests: [PersonaManifest] = [],
    available: Set<Notification.Name>,
    flags: FeatureFlags = .shared
) -> [PaletteAction] {
    var actions = PaletteAction.allActions.filter { action in
        flags.isNotificationVisible(action.notification)
            && available.contains(action.notification)
    }
    for cmd in extensionCommands {
        actions.append(PaletteAction(
            id: "ext.\(cmd.id)",
            title: "Ext: \(cmd.title)",
            icon: "puzzlepiece.extension",
            shortcut: cmd.keybinding,
            notification: .extensionCommandExecute
        ))
    }
    for manifest in agentManifests where manifest.isRepoAgentManifest {
        actions.append(PaletteAction(
            id: "agent.\(manifest.id)",
            title: "AI: Run \(manifest.name)",
            icon: manifest.iconName,
            shortcut: nil,
            notification: .focusAIChat,
            persona: manifest
        ))
    }
    return actions
}

extension PersonaManifest {
    var isRepoAgentManifest: Bool {
        fixtures.contains { $0.name == RepoAgentDefinition.fixtureName }
    }
}

// MARK: - Fuzzy Match Result

struct FuzzyMatch {
    let path: String
    let relativePath: String
    let score: Int
    let matchedIndices: [Int]
}

// MARK: - File Scanner

let defaultHiddenNames: Set<String> = [
    ".git", ".build", ".swiftpm", "DerivedData", "xcuserdata",
    ".DS_Store", "node_modules", ".env", "__pycache__", ".cache",
    "Burin Code.app", ".next", "dist", "build", ".gradle",
    ".idea", ".vscode", "Pods", "Carthage", ".turbo"
]

struct ProjectFileListing {
    var files: [String] = []
    /// A watch on the root does not report changes behind a linked directory.
    var followedDirectoryLink = false
}

/// Recursively collect all non-hidden files under `rootPath`, skipping directories in `hiddenNames`.
/// Runs on whichever thread the caller uses — always call from a background Task to avoid blocking the main thread.
func collectProjectFiles(from rootPath: String, hiddenNames: Set<String> = defaultHiddenNames) -> [String] {
    listProjectFiles(from: rootPath, hiddenNames: hiddenNames).files
}

func listProjectFiles(from rootPath: String, hiddenNames: Set<String> = defaultHiddenNames) -> ProjectFileListing {
    let fm = FileManager.default
    var listing = ProjectFileListing()

    func scan(_ dirPath: String, depth: Int) {
        guard depth < 15 else { return }
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: dirPath)
        } catch {
            commandPaletteLogger.error("Failed to enumerate command palette files in \(dirPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        for entry in entries {
            guard !hiddenNames.contains(entry) else { continue }
            guard !entry.hasPrefix(".") else { continue }

            let fullPath = (dirPath as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                if !listing.followedDirectoryLink, (try? fm.destinationOfSymbolicLink(atPath: fullPath)) != nil {
                    listing.followedDirectoryLink = true
                }
                scan(fullPath, depth: depth + 1)
            } else {
                listing.files.append(fullPath)
            }
        }
    }

    scan(rootPath, depth: 0)
    return listing
}

/// A project's files, prepared for ranking.
struct CommandPaletteFileIndex: Sendable {
    let files: [String]
    let relativePaths: [String]
    let fuzzy: PathFuzzyIndex

    init(rootPath: String, files: [String]) {
        // Paths built by Foundation are bridged strings, slow to compare and slice.
        let native = files.map { path in
            var path = path
            path.makeContiguousUTF8()
            return path
        }
        self.files = native
        relativePaths = native.map { String($0.dropFirst(rootPath.count + 1)) }
        fuzzy = PathFuzzyIndex(paths: relativePaths)
    }

    func match(_ file: Int, score: Int = 0, matchedIndices: [Int] = []) -> FuzzyMatch {
        FuzzyMatch(path: files[file], relativePath: relativePaths[file], score: score, matchedIndices: matchedIndices)
    }
}

func normalizedCommandPalettePrefixQuery(_ query: String) -> String {
    query
        .trimmingCharacters(in: .whitespaces)
        .lowercased()
        .components(separatedBy: CharacterSet(charactersIn: " ./_+-"))
        .joined()
}

/// How strongly the query, with separators removed, starts a name in the path.
func commandPalettePrefixRank(
    for entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex, normalizedQuery: PathFuzzyIndex.Query
) -> Int {
    let query = normalizedQuery.units
    guard !query.isEmpty, normalizedQuery.characterMask & ~entry.characterMask == 0 else { return 0 }

    let filenameStart = entry.filenameStart
    let offset = index.firstOccurrence(of: query, in: entry, from: filenameStart)
    if offset == filenameStart {
        let end = filenameStart + query.count
        if end == entry.stemEnd { return 6000 }
        if end == entry.count { return 5800 }
        return end < entry.stemEnd ? 5200 : 5000
    }
    if index.matches(query, in: entry, at: 0) { return 4400 }
    for position in 0..<filenameStart
    where index.units[entry.start + position] == 0x2F && index.matches(query, in: entry, at: position + 1) {
        return 4000
    }
    guard let offset else { return 0 }
    return offset + query.count <= entry.stemEnd ? 2800 : 2400
}

/// Pure function that produces the command palette file list for a given
/// state. Extracted so it can be exhaustively tested without standing up a
/// SwiftUI view — the view just calls this and renders the result.
///
/// - Empty query → lead with recently-opened files (most-recent-first), then
///   pad with the default alphabetical/length-sorted list.
/// - Non-empty query → pure fuzzy-match ordering. Recency is tracked via the
///   returned `recentPaths` set (for badge rendering only); it never reorders
///   typed results.
func computeCommandPaletteFileResults(
    query: String,
    index: CommandPaletteFileIndex,
    recentlyOpenedFiles: [String],
    maxResults: Int
) -> (results: [FuzzyMatch], recentPaths: Set<String>) {
    let recentPaths = Set(recentlyOpenedFiles)
    let ranked = rankCommandPaletteFileMatches(query: query, index: index, maxResults: maxResults)
    guard query.trimmingCharacters(in: .whitespaces).isEmpty, !recentPaths.isEmpty else { return (ranked, recentPaths) }

    var recentFiles: [String: Int] = [:]
    // Hashing every path is slow. Few share a length with a recent file.
    let lengths = Set(recentPaths.map(\.utf8.count))
    for (file, path) in index.files.enumerated() where lengths.contains(path.utf8.count) && recentPaths.contains(path) {
        recentFiles[path] = file
    }
    var seen = Set<String>()
    let recents = recentlyOpenedFiles.compactMap { path in
        recentFiles[path].flatMap { seen.insert(path).inserted ? index.match($0) : nil }
    }
    let padding = ranked.filter { !seen.contains($0.path) }
    return (Array((recents + padding).prefix(maxResults)), recentPaths)
}

private struct RankedPaletteFile {
    let file: Int
    let prefixRank: Int
    let score: Int
    let pathLength: Int
    var matchedIndices: [Int] = []

    func precedes(_ other: RankedPaletteFile, in index: CommandPaletteFileIndex) -> Bool {
        if prefixRank != other.prefixRank { return prefixRank > other.prefixRank }
        if score != other.score { return score > other.score }
        if pathLength != other.pathLength { return pathLength < other.pathLength }
        return index.relativePaths[file]
            .localizedCaseInsensitiveCompare(index.relativePaths[other.file]) == .orderedAscending
    }
}

/// The best `maxResults` files, best first. Returns early with an incomplete
/// list when the surrounding task is cancelled.
func rankCommandPaletteFileMatches(
    query: String,
    index: CommandPaletteFileIndex,
    maxResults: Int
) -> [FuzzyMatch] {
    let fuzzy = index.fuzzy
    guard maxResults > 0,
          let scoreQuery = fuzzy.prepare(PathFuzzyScorer.normalizedQueryCharacters(query)) else { return [] }
    let prefixQuery = fuzzy.prepare(normalizedCommandPalettePrefixQuery(query))

    var scorer = PathFuzzyScorer()
    var best: [RankedPaletteFile] = []
    for (file, entry) in fuzzy.entries.enumerated() {
        if file.isMultiple(of: 1024), Task.isCancelled { break }
        guard let score = scorer.score(scoreQuery, entry: entry, in: fuzzy) else { continue }
        var candidate = RankedPaletteFile(
            file: file,
            prefixRank: prefixQuery.map { commandPalettePrefixRank(for: entry, in: fuzzy, normalizedQuery: $0) } ?? 0,
            score: score,
            pathLength: entry.length
        )
        if best.count == maxResults {
            guard candidate.precedes(best[maxResults - 1], in: index) else { continue }
            best.removeLast()
        }
        candidate.matchedIndices = scorer.matchedIndices(for: scoreQuery)
        // Files that compare equal keep their listed order.
        let position = best.firstIndex { candidate.precedes($0, in: index) } ?? best.count
        best.insert(candidate, at: position)
    }
    return best.map { index.match($0.file, score: $0.score, matchedIndices: $0.matchedIndices) }
}

// MARK: - Icon Helper

func iconForFile(_ path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "swift":
        return "swift"
    case "ts", "tsx":
        return "t.square"
    case "js", "jsx":
        return "j.square"
    default:
        return "doc"
    }
}
