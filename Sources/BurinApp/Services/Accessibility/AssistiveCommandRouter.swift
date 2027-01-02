//
//  AssistiveCommandRouter.swift
//  burin
//
//  URL-command bridge for macOS Voice Control, Shortcuts, switch controls,
//  and gaze/dwell tools that can open custom URLs.
//

import Foundation

enum AssistiveCommandUserInfoKey {
    static let insertText = "insertText"
    static let appendText = "appendText"
    static let onlyIfEmpty = "onlyIfEmpty"
    static let submit = "submit"
    static let queuedProjectPromptID = "queuedProjectPromptID"
    static let submitSynchronously = "submitSynchronously"
}

/// The commands of `burin://assistive/...`.
enum AssistiveCommand: String, CaseIterable {
    case dictate
    case focusChat = "focus-chat"
    case openCommandPalette = "open-command-palette"
    case openActionPalette = "open-action-palette"
    case openHome = "open-home"
    case openSettings = "open-settings"
    case nextTab = "next-tab"
    case previousTab = "previous-tab"
    case startPlan = "start-plan"
    case runLastBuild = "run-last-build"
    case openFile = "open-file"
}

@MainActor
enum AssistiveCommandRouter {
    /// The folder a link may open files from, which is that of the project in
    /// front. Tests supply their own.
    static var projectRootProvider: @MainActor () -> String? = { ProjectWindows.shared.frontProjectRoot }

    @discardableResult
    static func route(_ url: URL, notificationCenter: NotificationCenter = .default) -> Bool {
        guard url.scheme == "burin",
              ["accessibility", "assistive", "command"].contains(url.host ?? "") else {
            return false
        }

        guard let command = commandName(from: url).flatMap(AssistiveCommand.init) else { return false }
        switch command {
        case .focusChat:
            notificationCenter.post(name: .focusAIChat, object: nil)
        case .dictate:
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            if let text = items?.first(where: { $0.name == "text" })?.value, !text.isEmpty {
                ProjectWindows.shared.frontServices?.fillMessageBox(text)
            } else {
                notificationCenter.post(name: .focusAIChat, object: nil)
            }
        case .openCommandPalette:
            notificationCenter.post(name: .commandPalette, object: nil)
        case .openActionPalette:
            notificationCenter.post(name: .actionPalette, object: nil)
        case .openHome:
            notificationCenter.post(name: .openHomeDashboard, object: nil)
        case .openSettings:
            notificationCenter.post(name: .openSettings, object: nil)
        case .nextTab:
            notificationCenter.post(name: .nextTab, object: nil)
        case .previousTab:
            notificationCenter.post(name: .previousTab, object: nil)
        case .startPlan:
            notificationCenter.post(name: .startPlanMode, object: nil)
        case .runLastBuild:
            ProjectWindows.shared.frontServices?.fillMessageBox(EditorServices.buildRequest)
        case .openFile:
            routeOpenFile(url, notificationCenter: notificationCenter)
        }
        return true
    }

    private static func commandName(from url: URL) -> String? {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryCommand = components?.queryItems?.first {
            ["command", "action", "name"].contains($0.name)
        }?.value
        if let queryCommand, !queryCommand.isEmpty {
            return queryCommand
        }
        return url.pathComponents.dropFirst().first
    }

    private static func routeOpenFile(
        _ url: URL,
        notificationCenter: NotificationCenter
    ) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !path.isEmpty else {
            return
        }
        // F5 mitigation: scope open-file URLs to the currently opened project
        // root. Without this an attacker-supplied burin://assistive/open-file
        // link can navigate the editor to /etc/passwd, ~/.ssh/id_rsa, etc.
        // Refuse paths outside the project root entirely.
        guard let resolved = resolveProjectScopedPath(path) else {
            return
        }
        var userInfo: [String: Any] = ["filePath": resolved, Notification.isFromPerson: true]
        if let lineText = components.queryItems?.first(where: { $0.name == "line" })?.value,
           let line = Int(lineText) {
            userInfo["line"] = line
        }
        notificationCenter.post(name: .openFileInEditor, object: nil, userInfo: userInfo)
    }

    // MARK: - Project scoping

    /// Resolve `path` against the current project root, refusing anything
    /// that lands outside that root. Returns nil when there's no project
    /// open (we can't determine scope) or when the resolved path escapes
    /// the root.
    static func resolveProjectScopedPath(_ path: String) -> String? {
        guard let root = projectRootProvider(), !root.isEmpty else {
            return nil
        }
        let normalizedRoot = (root as NSString).standardizingPath
        let rootURL = URL(fileURLWithPath: normalizedRoot).standardizedFileURL

        let candidate: URL
        if path.hasPrefix("/") || path.hasPrefix("~") {
            let expanded = (path as NSString).expandingTildeInPath
            candidate = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidate = rootURL.appendingPathComponent(path).standardizedFileURL
        }

        let rootPath = rootURL.path
        let candidatePath = candidate.path
        guard candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/") else {
            return nil
        }
        return candidatePath
    }
}
