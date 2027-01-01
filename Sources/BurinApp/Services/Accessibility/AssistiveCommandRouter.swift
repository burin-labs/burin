//
//  AssistiveCommandRouter.swift
//  burin
//
//  URL-command bridge for macOS Voice Control, Shortcuts, switch controls,
//  and gaze/dwell tools that can open custom URLs.
//

import Foundation
import BurinCore

enum AssistiveCommandUserInfoKey {
    static let insertText = "insertText"
    static let appendText = "appendText"
    static let submit = "submit"
    static let queuedProjectPromptID = "queuedProjectPromptID"
    static let submitSynchronously = "submitSynchronously"
}

enum AssistiveCommandRouter {
    /// Override for the project-root resolver. Test surfaces can supply a
    /// fixture root; production code uses the live recent-project store.
    /// Lock-guarded so the global is concurrency-safe without `nonisolated(unsafe)`.
    private static let projectRootProviderBox = MutexBox<@Sendable () -> String?>(
        initialState: { AssistiveCommandRouter.currentProjectRoot() }
    )
    static var projectRootProvider: @Sendable () -> String? {
        get { projectRootProviderBox.withLock { $0 } }
        set { projectRootProviderBox.withLock { $0 = newValue } }
    }

    @discardableResult
    static func route(_ url: URL, notificationCenter: NotificationCenter = .default) -> Bool {
        guard url.scheme == "burin",
              ["accessibility", "assistive", "command"].contains(url.host ?? "") else {
            return false
        }

        guard let command = commandName(from: url) else { return false }
        switch command {
        case "focus-chat":
            notificationCenter.post(name: .focusAIChatInput, object: nil)
        case "dictate":
            routeDictation(url, notificationCenter: notificationCenter)
        case "open-command-palette":
            notificationCenter.post(name: .commandPalette, object: nil)
        case "open-action-palette":
            notificationCenter.post(name: .actionPalette, object: nil)
        case "open-home":
            notificationCenter.post(name: .openHomeDashboard, object: nil)
        case "open-settings":
            notificationCenter.post(name: .openSettings, object: nil)
        case "next-tab":
            notificationCenter.post(name: .nextTab, object: nil)
        case "previous-tab":
            notificationCenter.post(name: .previousTab, object: nil)
        case "start-plan":
            notificationCenter.post(name: .startPlanMode, object: nil)
        case "run-last-build":
            notificationCenter.post(name: .runLastBuildCommand, object: nil)
        case "open-file":
            routeOpenFile(url, notificationCenter: notificationCenter)
        default:
            return false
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

    private static func routeDictation(
        _ url: URL,
        notificationCenter: NotificationCenter
    ) {
        // F5 mitigation: a URL handler from any browser must NEVER cause the
        // chat input to auto-submit. We always insert as a draft; the user
        // makes the explicit submit decision themselves. We deliberately
        // ignore any `submit` / `auto_submit` query param.
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let text = components.queryItems?.first(where: { $0.name == "text" })?.value,
              !text.isEmpty else {
            notificationCenter.post(name: .focusAIChatInput, object: nil)
            return
        }
        let append = components.queryItems?.first(where: { $0.name == "append" })?.value != "false"
        notificationCenter.post(
            name: .focusAIChatInput,
            object: nil,
            userInfo: [
                AssistiveCommandUserInfoKey.insertText: text,
                AssistiveCommandUserInfoKey.appendText: append
            ]
        )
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

    /// Live project-root resolver. Reads from RecentProjectsStore so the
    /// scope tracks whatever the user most recently opened. Returns nil
    /// when no project has been opened yet.
    private static func currentProjectRoot() -> String? {
        // RecentProjectsStore lives on @MainActor; this URL handler can be
        // called from non-main contexts so we go through a synchronous
        // bridge that reads from a thread-safe snapshot.
        AssistiveCommandRouterProjectRoot.shared.path
    }
}

/// Thread-safe cache of "current project root" that the @MainActor IDE
/// code updates when a workspace opens. Reads happen from arbitrary
/// threads (URL handler may dispatch off main during testing).
final class AssistiveCommandRouterProjectRoot: @unchecked Sendable {
    static let shared = AssistiveCommandRouterProjectRoot()
    private let lock = NSLock()
    private var _path: String?

    var path: String? {
        lock.lock()
        defer { lock.unlock() }
        return _path
    }

    func set(_ value: String?) {
        lock.lock()
        defer { lock.unlock() }
        _path = value
    }
}
