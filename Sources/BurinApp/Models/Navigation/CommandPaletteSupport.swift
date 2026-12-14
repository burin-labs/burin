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
        PaletteAction.catalogued(id: "toggleSidebar", icon: "sidebar.right", shortcut: "\u{2318}B", notification: .toggleSidebar),
        PaletteAction.catalogued(id: "newFile", icon: "doc.badge.plus", shortcut: "\u{2318}N", notification: .newFile),
        PaletteAction.catalogued(id: "saveFile", icon: "square.and.arrow.down", shortcut: defaultShortcut(.save), notification: .saveFile),
        PaletteAction.catalogued(id: "saveAll", icon: "square.and.arrow.down.on.square", shortcut: "\u{21E7}\u{2318}S", notification: .saveAllFiles),
        PaletteAction.catalogued(id: "openSettings", icon: "gear", shortcut: defaultShortcut(.settings), notification: .openSettings),
        PaletteAction.catalogued(id: "openFolder", icon: "folder.badge.plus", shortcut: defaultShortcut(.openFolder), notification: .openFolder),
        PaletteAction(id: "addRoot", title: "Add Root to Workspace", icon: "folder.badge.plus", shortcut: nil, notification: .addRootToWorkspace),
        PaletteAction(id: "composeDayPlan", title: "Compose Day Plan", icon: "calendar.badge.clock", shortcut: nil, notification: .composeDayPlan),
        PaletteAction(id: "reanchorWorkspace", title: "Re-anchor Session To...", icon: "scope", shortcut: nil, notification: .reanchorWorkspace),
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
        PaletteAction.catalogued(id: "goToLine", icon: "arrow.right.to.line", shortcut: "\u{2318}G", notification: .goToLine),
        PaletteAction.catalogued(id: "symbolSearch", icon: "number", shortcut: "\u{2318}T", notification: .symbolSearch),
        PaletteAction.catalogued(id: "gitCommit", icon: "arrow.triangle.branch", shortcut: "\u{21E7}\u{2318}C", notification: .gitCommit, group: "Git"),
        PaletteAction.catalogued(id: "gitPush", icon: "arrow.up.circle", shortcut: "\u{21E7}\u{2318}U", notification: .gitPush, group: "Git"),
        PaletteAction(id: "gitPull", title: "Git: Pull", icon: "arrow.down.circle", shortcut: "\u{21E7}\u{2318}L", notification: .gitPull),
        PaletteAction.catalogued(id: "toggleDiffView", icon: "doc.on.doc", shortcut: "\u{21E7}\u{2318}D", notification: .toggleDiffView),
        PaletteAction.catalogued(id: "toggleBlame", icon: "person.text.rectangle", shortcut: "\u{2325}\u{2318}B", notification: .toggleBlame),
        PaletteAction.catalogued(id: "splitEditorRight", icon: "rectangle.split.1x2", shortcut: "\u{2318}\\", notification: .splitEditorRight),
        PaletteAction.catalogued(id: "splitEditorDown", icon: "rectangle.split.2x1", shortcut: "\u{21E7}\u{2318}\\", notification: .splitEditorDown),
        PaletteAction.catalogued(id: "navigateBack", icon: "chevron.left", shortcut: "\u{2318}[", notification: .navigateBack),
        PaletteAction.catalogued(id: "navigateForward", icon: "chevron.right", shortcut: "\u{2318}]", notification: .navigateForward),
        PaletteAction.catalogued(id: "previousTab", icon: "arrow.left.square", shortcut: defaultShortcut(.previousTab), notification: .previousTab),
        PaletteAction.catalogued(id: "nextTab", icon: "arrow.right.square", shortcut: defaultShortcut(.nextTab), notification: .nextTab),
        PaletteAction.catalogued(id: "runSelectedConfiguration", icon: "play.fill", shortcut: "\u{2318}R", notification: .runSelectedConfiguration),
        PaletteAction(id: "editRunConfigurations", title: "Run: Edit Configurations", icon: "slider.horizontal.3", shortcut: nil, notification: .editRunConfigurations),
        PaletteAction.catalogued(id: "runBuild", icon: "hammer", shortcut: defaultShortcut(.runLastBuild), notification: .runLastBuildCommand),
        PaletteAction.catalogued(id: "closeTab", icon: "xmark.square", shortcut: defaultShortcut(.closeTab), notification: .closeTab),
        PaletteAction(id: "restartCurrentLSP", title: "LSP: Restart Current Language Server", icon: "arrow.clockwise.circle", shortcut: defaultShortcut(.restartLSP), notification: .restartCurrentLSP),
        PaletteAction(id: "restartAllLSP", title: "LSP: Restart All Language Servers", icon: "arrow.clockwise.circle.fill", shortcut: nil, notification: .restartAllLSP),
        PaletteAction(id: "showLSPStatus", title: "LSP: Show Language Server Status", icon: "server.rack", shortcut: nil, notification: .showLSPStatus),
        PaletteAction.catalogued(id: "projectDiff", icon: "arrow.triangle.branch", shortcut: "\u{21E7}\u{2318}D", notification: .projectDiff, group: "Git"),
        PaletteAction(id: "extensionBrowser", title: "Extensions: Browse Extensions", icon: "puzzlepiece.extension", shortcut: nil, notification: .extensionBrowser),
        PaletteAction(id: "reviewBranch", title: "Git: Review Branch", icon: "eye.circle", shortcut: "\u{2325}\u{21E7}R", notification: .reviewBranch),
        PaletteAction(id: "pairReview", title: "AI: Pair Review Working Changes", icon: "person.2.circle", shortcut: nil, notification: .pairReview)
    ]
}

func buildCommandPaletteActions(
    extensionCommands: [ContributionCommand] = [],
    agentManifests: [PersonaManifest] = [],
    flags: FeatureFlags = .shared
) -> [PaletteAction] {
    var actions = PaletteAction.allActions.filter { flags.isNotificationVisible($0.notification) }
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

struct RankedPaletteFileMatch {
    let match: FuzzyMatch
    let prefixRank: Int
    let pathLength: Int
}

// MARK: - File Scanner

let defaultHiddenNames: Set<String> = [
    ".git", ".build", ".swiftpm", "DerivedData", "xcuserdata",
    ".DS_Store", "node_modules", ".env", "__pycache__", ".cache",
    "Burin Code.app", ".next", "dist", "build", ".gradle",
    ".idea", ".vscode", "Pods", "Carthage", ".turbo"
]

/// Recursively collect all non-hidden files under `rootPath`, skipping directories in `hiddenNames`.
/// Runs on whichever thread the caller uses — always call from a background Task to avoid blocking the main thread.
func collectProjectFiles(from rootPath: String, hiddenNames: Set<String> = defaultHiddenNames) -> [String] {
    let fm = FileManager.default
    var results: [String] = []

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
                scan(fullPath, depth: depth + 1)
            } else {
                results.append(fullPath)
            }
        }
    }

    scan(rootPath, depth: 0)
    return results
}

func normalizedCommandPalettePrefixQuery(_ query: String) -> String {
    query
        .trimmingCharacters(in: .whitespaces)
        .lowercased()
        .components(separatedBy: CharacterSet(charactersIn: " ./_+-"))
        .joined()
}

func commandPalettePrefixRank(for relativePath: String, normalizedQuery: String) -> Int {
    guard !normalizedQuery.isEmpty else { return 0 }

    let relativeLower = relativePath.lowercased()
    let fileName = URL(fileURLWithPath: relativePath).lastPathComponent.lowercased()
    let fileStem = (fileName as NSString).deletingPathExtension

    if fileStem == normalizedQuery { return 6000 }
    if fileName == normalizedQuery { return 5800 }
    if fileStem.hasPrefix(normalizedQuery) { return 5200 }
    if fileName.hasPrefix(normalizedQuery) { return 5000 }
    if relativeLower.hasPrefix(normalizedQuery) { return 4400 }
    if relativeLower.split(separator: "/").contains(where: { $0.hasPrefix(normalizedQuery) }) { return 4000 }
    if fileStem.contains(normalizedQuery) { return 2800 }
    if fileName.contains(normalizedQuery) { return 2400 }
    return 0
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
    rootPath: String,
    allFiles: [String],
    recentlyOpenedFiles: [String],
    maxResults: Int
) -> (results: [FuzzyMatch], recentPaths: Set<String>) {
    let recentPaths = Set(recentlyOpenedFiles)
    let trimmed = query.trimmingCharacters(in: .whitespaces)

    if trimmed.isEmpty {
        let allFilesSet = Set(allFiles)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var seen = Set<String>()
        var results: [FuzzyMatch] = []

        for path in recentlyOpenedFiles where allFilesSet.contains(path) {
            guard seen.insert(path).inserted else { continue }
            let rel = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
            results.append(FuzzyMatch(path: path, relativePath: rel, score: 0, matchedIndices: []))
            if results.count >= maxResults {
                return (results, recentPaths)
            }
        }

        let fallback = rankCommandPaletteFileMatches(
            query: "",
            rootPath: rootPath,
            allFiles: allFiles,
            maxResults: maxResults
        )
        for match in fallback {
            guard seen.insert(match.path).inserted else { continue }
            results.append(match)
            if results.count >= maxResults { break }
        }
        return (results, recentPaths)
    }

    let ranked = rankCommandPaletteFileMatches(
        query: trimmed,
        rootPath: rootPath,
        allFiles: allFiles,
        maxResults: maxResults
    )
    return (ranked, recentPaths)
}

func rankCommandPaletteFileMatches(
    query: String,
    rootPath: String,
    allFiles: [String],
    maxResults: Int
) -> [FuzzyMatch] {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    let normalizedPrefixQuery = normalizedCommandPalettePrefixQuery(trimmed)

    let matches: [RankedPaletteFileMatch] = allFiles.compactMap { fullPath in
        let relative = String(fullPath.dropFirst(rootPath.count + 1))
        guard let result = PathFuzzyScorer.score(query: trimmed, target: relative) else {
            return nil
        }
        let match = FuzzyMatch(
            path: fullPath,
            relativePath: relative,
            score: result.score,
            matchedIndices: result.matchedIndices
        )
        return RankedPaletteFileMatch(
            match: match,
            prefixRank: commandPalettePrefixRank(for: match.relativePath, normalizedQuery: normalizedPrefixQuery),
            pathLength: relative.count
        )
    }

    return Array(
        matches.sorted {
            if $0.prefixRank != $1.prefixRank { return $0.prefixRank > $1.prefixRank }
            if $0.match.score != $1.match.score { return $0.match.score > $1.match.score }
            if $0.pathLength != $1.pathLength { return $0.pathLength < $1.pathLength }
            return $0.match.relativePath.localizedCaseInsensitiveCompare($1.match.relativePath) == .orderedAscending
        }
        .map(\.match)
        .prefix(maxResults)
    )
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
