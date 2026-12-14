//
//  OncallCaptainConfig.swift
//  BurinCore
//
//  Per-project oncall-captain configuration. Lives in
//  `<projectRoot>/.burin/personas/oncall_captain.toml` and supplies the
//  knobs the Burin Code surface needs to promote the post-merge
//  log-monitor steel thread (#564) into a managed `oncall_captain`
//  persona instance:
//
//  - Which log connector + query + delay drives the post-merge phase.
//  - The continuation prompt the supervisor delivers to the next
//    session wakeup.
//  - The escalation target the supervision bridge emits as the
//    handoff `to_persona` when the log followup flags an anomaly.
//
//  Values fall back to the existing `BURIN_PR_MONITOR_LOG_*` env vars
//  used by the steel thread, so the migration from env-only config to
//  TOML is non-breaking. When both are present the project TOML wins.
//

import Foundation
import TOMLDecoder

public struct OncallCaptainConfig: Equatable, Sendable {
    /// When `false`, the IDE/CLI surfaces refuse to wire a log
    /// followup at all — a no-op for repos that ship the persona
    /// package but don't want the post-merge phase to run yet.
    public let enabled: Bool

    /// Connector identifier (e.g. `"render-logs"`, `"datadog"`). When
    /// nil the post-merge phase is dormant and the env-var fallback
    /// path is consulted instead.
    public let connectorId: String?

    /// Query the connector should evaluate against the post-deploy log
    /// stream. Defaults match the steel-thread fixture so a fresh
    /// `.burin/personas/oncall_captain.toml` with just a `connector_id`
    /// works end-to-end.
    public let query: String

    /// Optional service / app label the connector scopes the query to.
    public let service: String?

    /// Delay between merge completion and the log query firing.
    public let delaySeconds: Int

    /// Continuation prompt delivered verbatim to the next session
    /// wakeup. The Workflow Center renders this prompt so the user can
    /// see what the on-call captain will be asked to do.
    public let prompt: String

    /// Stable persona instance identifier emitted on every supervision
    /// event so the IDE supervision pane can fold runs into one card.
    /// Defaults to `oncall_captain_<sanitized project name>` (computed
    /// lazily when the TOML omits an explicit id).
    public let personaInstanceID: String?

    /// Persona version the manifest is pinned to. Used as a
    /// canary-routing discriminator on the bridge.
    public let personaVersion: String

    /// Display name the supervision pane renders above the instance.
    /// Falls back to "Oncall Captain" when unset.
    public let displayName: String?

    /// Handoff target the supervision bridge emits when the log query
    /// flags an anomaly. Encoded ACP-style: `human:<address>` for an
    /// SRE rotation, or `persona:<name>` for another captain. Defaults
    /// to `human:primary-oncall` mirroring the bundled Harn fixture.
    public let escalationTarget: String

    /// Allowed side-effect classes that the escalation handoff is
    /// permitted to perform. The supervision bridge spec encodes these
    /// on the handoff artifact so the receiving surface knows what
    /// approvals are pre-granted.
    public let allowedSideEffects: [String]

    /// Maximum tool calls per run, enforced as the supervision
    /// equivalent of `agent_preset("oncall_captain")`'s default
    /// `with_rate_limit({max_calls: 50})` middleware.
    public let rateLimitMaxCalls: Int

    public init(
        enabled: Bool = true,
        connectorId: String? = nil,
        query: String = OncallCaptainConfig.defaultQuery,
        service: String? = nil,
        delaySeconds: Int = OncallCaptainConfig.defaultDelaySeconds,
        prompt: String = OncallCaptainConfig.defaultPrompt,
        personaInstanceID: String? = nil,
        personaVersion: String = OncallCaptainConfig.defaultPersonaVersion,
        displayName: String? = nil,
        escalationTarget: String = OncallCaptainConfig.defaultEscalationTarget,
        allowedSideEffects: [String] = OncallCaptainConfig.defaultAllowedSideEffects,
        rateLimitMaxCalls: Int = OncallCaptainConfig.defaultRateLimitMaxCalls
    ) {
        self.enabled = enabled
        self.connectorId = connectorId
        self.query = query
        self.service = service
        self.delaySeconds = max(0, delaySeconds)
        self.prompt = prompt
        self.personaInstanceID = personaInstanceID
        self.personaVersion = personaVersion
        self.displayName = displayName
        self.escalationTarget = escalationTarget
        self.allowedSideEffects = allowedSideEffects
        self.rateLimitMaxCalls = max(1, rateLimitMaxCalls)
    }

    public static let `default` = OncallCaptainConfig()

    public static let defaultQuery = "level=error"
    public static let defaultDelaySeconds = 600
    public static let defaultPrompt = "Diagnose any new errors in production logs since the merge."
    public static let defaultPersonaVersion = "0.1.0"
    public static let defaultEscalationTarget = "human:primary-oncall"
    public static let defaultAllowedSideEffects: [String] = ["external_api"]
    public static let defaultRateLimitMaxCalls = 50

    /// Lift this config into the `PRMonitorLogQueryFollowup` the
    /// steel-thread runner consumes today. Returns `nil` when the
    /// config is disabled or no connector is wired, signalling to the
    /// caller that the env-var fallback should be consulted instead.
    public func logQueryFollowup() -> PRMonitorLogQueryFollowup? {
        guard enabled, let connectorId, !connectorId.isEmpty else { return nil }
        return PRMonitorLogQueryFollowup(
            connectorId: connectorId,
            query: query,
            delaySeconds: delaySeconds,
            service: service,
            prompt: prompt
        )
    }

    /// Persona instance identifier the supervision bridge emits on
    /// every event. Stable across runs so the pane folds them into one
    /// card; deterministic on the project root so two clients land on
    /// the same id without coordinating.
    public func resolvedPersonaInstanceID(projectRoot: String?) -> String {
        if let personaInstanceID, !personaInstanceID.isEmpty {
            return personaInstanceID
        }
        let projectName: String
        if let projectRoot, !projectRoot.isEmpty {
            projectName = URL(fileURLWithPath: projectRoot)
                .lastPathComponent
                .lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        } else {
            projectName = ""
        }
        return projectName.isEmpty ? "oncall_captain_default" : "oncall_captain_\(projectName)"
    }
}

public enum OncallCaptainConfigLoader {
    /// Load `<projectRoot>/.burin/personas/oncall_captain.toml`. Falls
    /// back to the env-var-driven steel-thread defaults (so the
    /// existing dogfood path keeps working) when the file is absent or
    /// malformed.
    public static func load(
        projectRoot: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> OncallCaptainConfig {
        let fromFile: OncallCaptainConfig?
        if let projectRoot, WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: projectRoot,
            explicitTrust: workspaceTrust
        ).allowsProjectCapabilities {
            fromFile = loadFromFile(projectRoot: projectRoot, fileManager: fileManager)
        } else {
            fromFile = nil
        }
        return fromFile ?? envFallback(environment: environment)
    }

    /// Filename and path for the project-level TOML, exposed for docs
    /// and the "open config" affordance.
    public static let projectRelativePath = ".burin/personas/oncall_captain.toml"

    public static func projectConfigPath(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(projectRelativePath)
    }

    static func loadFromFile(
        projectRoot: String?,
        fileManager: FileManager
    ) -> OncallCaptainConfig? {
        guard let projectRoot, !projectRoot.isEmpty else { return nil }
        let path = projectConfigPath(projectRoot: projectRoot)
        guard fileManager.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let source = String(data: data, encoding: .utf8) else {
            return nil
        }
        return parse(toml: source)
    }

    static func envFallback(environment: [String: String]) -> OncallCaptainConfig {
        let connector = environment["BURIN_PR_MONITOR_LOG_CONNECTOR"]?.trimmedNonEmpty
        let query = environment["BURIN_PR_MONITOR_LOG_QUERY"]?.trimmedNonEmpty
            ?? OncallCaptainConfig.defaultQuery
        let prompt = environment["BURIN_PR_MONITOR_LOG_PROMPT"]?.trimmedNonEmpty
            ?? OncallCaptainConfig.defaultPrompt
        let service = environment["BURIN_PR_MONITOR_LOG_SERVICE"]?.trimmedNonEmpty
        let delay = environment["BURIN_PR_MONITOR_LOG_DELAY"].flatMap(Int.init)
            ?? OncallCaptainConfig.defaultDelaySeconds
        return OncallCaptainConfig(
            connectorId: connector,
            query: query,
            service: service,
            delaySeconds: delay,
            prompt: prompt
        )
    }

    static func parse(toml source: String) -> OncallCaptainConfig {
        guard let root = try? TOMLTable(source: source) else { return .default }
        let defaults = OncallCaptainConfig.default
        return OncallCaptainConfig(
            enabled: boolOrDefault(root, key: "enabled", default: defaults.enabled),
            connectorId: stringOrNil(root, key: "connector_id"),
            query: stringOrDefault(root, key: "query", default: defaults.query),
            service: stringOrNil(root, key: "service"),
            delaySeconds: intOrDefault(root, key: "delay_seconds", default: defaults.delaySeconds),
            prompt: stringOrDefault(root, key: "prompt", default: defaults.prompt),
            personaInstanceID: stringOrNil(root, key: "persona_instance_id"),
            personaVersion: stringOrDefault(root, key: "persona_version", default: defaults.personaVersion),
            displayName: stringOrNil(root, key: "display_name"),
            escalationTarget: stringOrDefault(root, key: "escalation_target", default: defaults.escalationTarget),
            allowedSideEffects: stringArrayOrDefault(
                root,
                key: "allowed_side_effects",
                default: defaults.allowedSideEffects
            ),
            rateLimitMaxCalls: intOrDefault(
                root,
                key: "rate_limit_max_calls",
                default: defaults.rateLimitMaxCalls
            )
        )
    }

    private static func boolOrDefault(_ table: TOMLTable, key: String, default fallback: Bool) -> Bool {
        guard table.contains(key: key),
              let value = try? table.bool(forKey: key) else { return fallback }
        return value
    }

    private static func intOrDefault(_ table: TOMLTable, key: String, default fallback: Int) -> Int {
        guard table.contains(key: key),
              let value = try? table.integer(forKey: key) else { return fallback }
        return Int(value)
    }

    private static func stringOrNil(_ table: TOMLTable, key: String) -> String? {
        guard table.contains(key: key),
              let value = try? table.string(forKey: key) else { return nil }
        return value.trimmedNonEmpty
    }

    private static func stringOrDefault(_ table: TOMLTable, key: String, default fallback: String) -> String {
        stringOrNil(table, key: key) ?? fallback
    }

    private static func stringArrayOrDefault(
        _ table: TOMLTable,
        key: String,
        default fallback: [String]
    ) -> [String] {
        guard table.contains(key: key),
              let array = try? table.array(forKey: key) else { return fallback }
        var result: [String] = []
        for i in 0..<array.count {
            if let str = try? array.string(atIndex: i) {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
            }
        }
        return result.isEmpty ? fallback : result
    }
}
