//
//  AgentSettings.swift
//  BurinCore
//
//  Cross-platform reader/writer for the top-level `agent` block in
//  `~/.burin/config.json` — machine-global, user-facing agent-behavior PRODUCT
//  settings, NOT server feature flags. This is
//  the Swift twin of the TUI's Rust `agent_config` module: both read and write
//  the SAME machine-global file and shape, so a toggle flipped in one surface is
//  honored by the other.
//
//  CRITICAL: the Harn agent-loop runtime cannot read `~/.burin` (its sandbox
//  roots are project + pipeline only), so a pipeline that read the file directly
//  would silently drop the user's choice. The host resolves these settings here
//  (unsandboxed) and injects them into the loop through the
//  `runtime.pipeline_input` contract (see `AgentPipelineRunner`).
//
//  Pure Foundation — no AppKit.
//

import Foundation

public struct AgentSettings: Codable, Equatable, Sendable {
    /// The inference terminal wrap-up setting. When `enabled` (the default), a
    /// non-natural terminal (budget/turn exhaustion, stuck, verify cap, forced
    /// no-progress, pace cutoff) may narrate its own truthful closing message via
    /// one tool-free, token-capped, short-timeout inference call over the run
    /// transcript, instead of a hardcoded template. Any failure degrades silently
    /// to the hardcoded floor, so it ships on; a user who prefers the terse floor
    /// turns it off.
    public struct TerminalWrapup: Codable, Equatable, Sendable {
        public var enabled: Bool

        public init(enabled: Bool = true) {
            self.enabled = enabled
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fallback = TerminalWrapup()
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        }
    }

    /// User-level rules. Another coding agent's personal file (`~/.codex/AGENTS.md`,
    /// `~/.claude/CLAUDE.md`, ...) is written for that agent and loads only when
    /// `includeOtherAgents` is set.
    public struct UserRules: Codable, Equatable, Sendable {
        public var includeOtherAgents: Bool

        public init(includeOtherAgents: Bool = false) {
            self.includeOtherAgents = includeOtherAgents
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            includeOtherAgents = try container.decodeIfPresent(Bool.self, forKey: .includeOtherAgents)
                ?? UserRules().includeOtherAgents
        }
    }

    /// Default per-session hard USD ceiling, armed when the user has not written
    /// one. The Swift twin of `DEFAULT_MAX_COST_USD` in the TUI's
    /// `agent_config` module; the two MUST stay equal, and
    /// `spec/config-schema.json` records the value both surfaces answer to.
    public static let defaultMaxCostUsd: Double = 1.0

    /// Machine-global default hard ceiling for each new agent session. Harn
    /// owns enforcement; Burin surfaces persist and project the typed policy.
    ///
    /// This is the PERSISTED shape, and it is three-valued: a field is absent
    /// (take the product default), present (take the written value), or
    /// suppressed by `enabled == false` (no ceiling at all). Read ``resolved``
    /// to learn what is actually in force. Reading `maxCostUsd` directly to
    /// decide whether a cap exists is wrong: absent means the default is armed.
    public struct SpendingLimits: Codable, Equatable, Sendable {
        /// Whether any ceiling arms at all. Default true. Setting it false is
        /// the only way to run with no spend ceiling, and every surface reports
        /// that choice as an explicit absence rather than a number.
        public var enabled: Bool
        public var maxCostUsd: Double?
        public var maxTokens: UInt64?

        public init(
            enabled: Bool = true,
            maxCostUsd: Double? = nil,
            maxTokens: UInt64? = nil
        ) {
            self.enabled = enabled
            self.maxCostUsd = maxCostUsd
            self.maxTokens = maxTokens
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fallback = SpendingLimits()
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
            maxCostUsd = try container.decodeIfPresent(Double.self, forKey: .maxCostUsd)
            maxTokens = try container.decodeIfPresent(UInt64.self, forKey: .maxTokens)
        }

        public var normalized: SpendingLimits {
            SpendingLimits(
                enabled: enabled,
                maxCostUsd: maxCostUsd.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                maxTokens: maxTokens.flatMap { $0 > 0 ? $0 : nil }
            )
        }

        /// The ceilings actually in force: the product default fills an absent
        /// cost, and `enabled == false` clears every dimension. Every surface
        /// that arms or reports a ceiling reads THIS.
        public var resolved: SpendingLimits {
            guard enabled else {
                return SpendingLimits(enabled: false, maxCostUsd: nil, maxTokens: nil)
            }
            let clean = normalized
            return SpendingLimits(
                enabled: true,
                maxCostUsd: clean.maxCostUsd ?? AgentSettings.defaultMaxCostUsd,
                maxTokens: clean.maxTokens
            )
        }
    }

    public var terminalWrapup: TerminalWrapup
    public var spendingLimits: SpendingLimits
    public var userRules: UserRules

    public init(
        terminalWrapup: TerminalWrapup = TerminalWrapup(),
        spendingLimits: SpendingLimits = SpendingLimits(),
        userRules: UserRules = UserRules()
    ) {
        self.terminalWrapup = terminalWrapup
        self.spendingLimits = spendingLimits
        self.userRules = userRules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = AgentSettings()
        terminalWrapup = try container.decodeIfPresent(TerminalWrapup.self, forKey: .terminalWrapup)
            ?? fallback.terminalWrapup
        spendingLimits = try container.decodeIfPresent(SpendingLimits.self, forKey: .spendingLimits)
            ?? fallback.spendingLimits
        userRules = try container.decodeIfPresent(UserRules.self, forKey: .userRules)
            ?? fallback.userRules
    }

    /// Whether the inference terminal wrap-up arms. Default ON.
    public var terminalWrapupEnabled: Bool {
        terminalWrapup.enabled
    }

    /// The agent settings every host injects into the pipeline input, keyed by
    /// their `llm_pipeline_input.json` names. The sandboxed pipeline cannot read
    /// `~/.burin/config.json`, so every Swift emitter merges this one table
    /// rather than listing keys itself.
    public var pipelineInputFields: [String: Bool] {
        [
            "terminal_wrapup_enabled": terminalWrapupEnabled,
            "user_rules_include_other_agents": userRules.includeOtherAgents
        ]
    }

    /// The pipeline-input keys the host owns. A builder applies them after every
    /// other overlay, and no overlay (a persona fixture, for one) may set them:
    /// the person's config decides these, not the data a run was launched with.
    public static let pipelineInputKeys: Set<String> = Set(AgentSettings().pipelineInputFields.keys)

    // MARK: - Persistence

    private static let rootKey = "agent"

    /// Absolute path to the shared machine-global config file. Sibling keys
    /// (e.g. `tui`, `notifications`) live in the same document and must not be
    /// clobbered.
    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// Load the persisted settings, or defaults when the file / block is absent
    /// or unreadable. Never throws — a partial or malformed document degrades to
    /// defaults for the missing pieces.
    public static func load(path: String = configPath()) -> AgentSettings {
        (try? BurinConfigFile.read(path: path, keyPath: [rootKey], defaultValue: Self())) ?? Self()
    }

    /// Load, mutate, and persist — merging only the `agent` block back into the
    /// existing root object so sibling keys survive.
    @discardableResult
    public static func update(
        path: String = configPath(),
        _ mutate: (inout AgentSettings) -> Void
    ) throws -> AgentSettings {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: AgentSettings(),
            mutate
        )
    }

    /// Save the cost ceiling alone: the file's other values, a token ceiling
    /// included, stay as they were written.
    public static func saveMaxCostUsd(_ dollars: Double, path: String = configPath()) throws {
        _ = try BurinConfigFile.update(
            path: path, keyPath: [rootKey, "spendingLimits", "maxCostUsd"], defaultValue: Double?.none
        ) { $0 = dollars }
    }

    /// Switch the ceilings on or off alone, keeping the amounts for later.
    public static func saveSpendingLimitsEnabled(_ enabled: Bool, path: String = configPath()) throws {
        _ = try BurinConfigFile.update(
            path: path, keyPath: [rootKey, "spendingLimits", "enabled"], defaultValue: Bool?.none
        ) { $0 = enabled }
    }
}
