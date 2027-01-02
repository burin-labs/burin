//
//  AuthorModeConfig.swift
//  BurinCore
//
//  Per-repo authorship-mode configuration for the commit/PR flow
//  (Identity B5). Lives in `<projectRoot>/.burin/author-mode.toml` and
//  records whether agent-assisted changes are committed as the human
//  (with a Co-Authored-By trailer for the Burin agent) or directly as
//  the agent ("bot-authored", Devin/Copilot style). The actual
//  byline/trailer text is rendered by Harn's `std/disclosure`; this
//  config only carries the human's choice plus an optional override of
//  the Burin agent's recorded identity.
//

import Foundation
import TOMLDecoder

/// How an agent-assisted commit/PR is attributed.
public enum AuthorMode: String, Equatable, Sendable, CaseIterable {
    /// You author the commit; the Burin agent is recorded as a
    /// `Co-Authored-By` trailer. DCO sign-off stays human-only.
    case human
    /// The Burin agent authors the commit directly; no human co-author
    /// trailer is added.
    case bot
}

/// The recorded identity of the Burin agent in disclosure artifacts.
/// Defaults to the built-in Burin agent; a repo can override it (e.g.
/// to a real GitHub App bot account) without touching code.
public struct AuthorAgentIdentity: Equatable, Sendable {
    public let name: String
    public let email: String
    public let login: String?

    public init(name: String, email: String, login: String? = nil) {
        self.name = name
        self.email = email
        self.login = login
    }

    /// Stable RFC 8693 subject id for the Burin agent actor.
    public static let subject = "agent:burin"

    /// Built-in default identity used when a repo has not overridden it.
    public static let `default` = AuthorAgentIdentity(
        name: "Burin Agent",
        email: "agent@burincode.com",
        login: "burin-agent[bot]"
    )

    public func principal() -> AuthorPrincipal {
        AuthorPrincipal(
            subject: AuthorAgentIdentity.subject,
            name: name,
            email: email,
            login: login,
            isHuman: false
        )
    }
}

public struct AuthorModeConfig: Equatable, Sendable {
    public let mode: AuthorMode
    public let agent: AuthorAgentIdentity

    public init(mode: AuthorMode = .human, agent: AuthorAgentIdentity = .default) {
        self.mode = mode
        self.agent = agent
    }

    public static let `default` = AuthorModeConfig()

    /// Return a copy with `mode` replaced — used by the commit/PR UI
    /// toggle before persisting.
    public func with(mode: AuthorMode) -> AuthorModeConfig {
        AuthorModeConfig(mode: mode, agent: agent)
    }
}

public enum AuthorModeConfigStore {
    static let relativePath = ".burin/author-mode.toml"

    private static func path(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(relativePath)
    }

    /// Load `<projectRoot>/.burin/author-mode.toml`. Missing or malformed
    /// file → `.default` (the choice is best-effort and must never break
    /// committing).
    public static func load(
        projectRoot: String?,
        fileManager: FileManager = .default
    ) -> AuthorModeConfig {
        guard let projectRoot, !projectRoot.isEmpty else { return .default }
        let path = path(projectRoot: projectRoot)
        guard fileManager.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let source = String(data: data, encoding: .utf8) else {
            return .default
        }
        return parse(toml: source)
    }

    /// The settings a commit uses. The folder names its agent once it is trusted.
    public static func forCommit(projectRoot: String?) -> AuthorModeConfig {
        let config = load(projectRoot: projectRoot)
        guard let projectRoot,
              WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else {
            return AuthorModeConfig(mode: config.mode)
        }
        return config
    }

    /// Persist the chosen `mode` (and any agent override) to the per-repo
    /// config, creating `.burin/` if needed. Throws on I/O failure so the
    /// UI can surface a save error.
    public static func save(
        _ config: AuthorModeConfig,
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws {
        let path = path(projectRoot: projectRoot)
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
        let directory = (path as NSString).deletingLastPathComponent
        try fileManager.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true
        )
        try serialize(config).write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func parse(toml source: String) -> AuthorModeConfig {
        guard let root = try? TOMLTable(source: source) else { return .default }
        let author = try? root.table(forKey: "author")
        let mode = (author?.stringOrNil("mode")).flatMap(AuthorMode.init(rawValue:))
            ?? AuthorModeConfig.default.mode

        let defaults = AuthorAgentIdentity.default
        let agentTable = try? author?.table(forKey: "agent")
        let agent = AuthorAgentIdentity(
            name: agentTable?.stringOrNil("name") ?? defaults.name,
            email: agentTable?.stringOrNil("email") ?? defaults.email,
            login: agentTable?.stringOrNil("login") ?? defaults.login
        )
        return AuthorModeConfig(mode: mode, agent: agent)
    }

    static func serialize(_ config: AuthorModeConfig) -> String {
        var lines = [
            "# Burin authorship mode for agent-assisted commits and PRs.",
            "# \"human\" — you author the commit; the Burin agent is recorded as a",
            "#           Co-Authored-By trailer (DCO sign-off stays human-only).",
            "# \"bot\"   — the Burin agent authors the commit directly.",
            "[author]",
            "mode = \"\(config.mode.rawValue)\""
        ]
        let agent = config.agent
        if agent != .default {
            lines.append("")
            lines.append("[author.agent]")
            lines.append("name = \(tomlString(agent.name))")
            lines.append("email = \(tomlString(agent.email))")
            if let login = agent.login, !login.isEmpty {
                lines.append("login = \(tomlString(login))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

private extension TOMLTable {
    /// Trimmed non-empty string for `key`, or `nil` when absent/blank.
    func stringOrNil(_ key: String) -> String? {
        guard contains(key: key), let value = try? string(forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
