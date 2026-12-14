//
//  SignalsSettings.swift
//  BurinCore
//
//  Cross-platform reader for the top-level `signals` block in
//  `~/.burin/config.json`: whether this machine's sessions take ambient signals
//  (main went red, a production alert fired) and which ones. Swift twin of the
//  TUI's Rust `signals_config`; both decode
//  `test-fixtures/signals-config.canonical.json` so the two schemas cannot
//  drift and drop each other's fields on re-encode.
//
//  Hosts inject `pipelineInputValue` as the typed `signals` pipeline input. The
//  pipeline validates quiet-hours syntax and owns the acceptance policy.
//

import Foundation

public struct SignalsSettings: Codable, Equatable, Sendable {
    /// The least severe signal a session takes. Raw values are the wire contract.
    public enum Severity: String, Codable, Sendable, Equatable, CaseIterable {
        case info, warning, urgent
    }

    /// Where a signal goes when no running session works in its repository.
    public enum Fallback: String, Codable, Sendable, Equatable, CaseIterable {
        case mostRecentSession, none
    }

    /// Local `HH:MM` bounds, kept as strings: the pipeline validates them once.
    public struct QuietHours: Codable, Equatable, Sendable {
        public var start: String?
        public var end: String?

        public init(start: String? = nil, end: String? = nil) {
            self.start = start
            self.end = end
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(start, forKey: .start)
            try container.encode(end, forKey: .end)
        }
    }

    public var enabled: Bool
    public var dispatchIntervalSeconds: UInt32
    public var showInTranscript: Bool
    public var minimumSeverity: Severity
    public var mutedMonitors: [String]
    public var quietHours: QuietHours
    public var fallback: Fallback

    public init(
        enabled: Bool = true,
        dispatchIntervalSeconds: UInt32 = 60,
        showInTranscript: Bool = false,
        minimumSeverity: Severity = .info,
        mutedMonitors: [String] = [],
        quietHours: QuietHours = QuietHours(),
        fallback: Fallback = .mostRecentSession
    ) {
        self.enabled = enabled
        self.dispatchIntervalSeconds = dispatchIntervalSeconds
        self.showInTranscript = showInTranscript
        self.minimumSeverity = minimumSeverity
        self.mutedMonitors = mutedMonitors
        self.quietHours = quietHours
        self.fallback = fallback
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallbackValue = SignalsSettings()
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallbackValue.enabled
        dispatchIntervalSeconds = try container.decodeIfPresent(UInt32.self, forKey: .dispatchIntervalSeconds)
            ?? fallbackValue.dispatchIntervalSeconds
        showInTranscript = try container.decodeIfPresent(Bool.self, forKey: .showInTranscript)
            ?? fallbackValue.showInTranscript
        minimumSeverity = try container.decodeIfPresent(Severity.self, forKey: .minimumSeverity)
            ?? fallbackValue.minimumSeverity
        mutedMonitors = try container.decodeIfPresent([String].self, forKey: .mutedMonitors)
            ?? fallbackValue.mutedMonitors
        quietHours = try container.decodeIfPresent(QuietHours.self, forKey: .quietHours)
            ?? fallbackValue.quietHours
        fallback = try container.decodeIfPresent(Fallback.self, forKey: .fallback) ?? fallbackValue.fallback
    }

    /// The typed `signals` pipeline input, with the `llm_pipeline_input.json`
    /// field names. Rust's `signals_pipeline_input_overlay` emits the same object.
    public var pipelineInputValue: HarnValue {
        .dict([
            "enabled": .bool(enabled),
            "show_in_transcript": .bool(showInTranscript),
            "minimum_severity": .string(minimumSeverity.rawValue),
            "muted_monitors": .list(mutedMonitors.map(HarnValue.string)),
            "quiet_hours": .dict([
                "start": quietHours.start.map(HarnValue.string) ?? .nilValue,
                "end": quietHours.end.map(HarnValue.string) ?? .nilValue
            ]),
            "fallback": .string(fallback.rawValue)
        ])
    }

    // MARK: - Persistence

    private static let rootKey = "signals"

    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// The persisted settings, or defaults when the file or block is absent or
    /// unreadable. Never throws.
    public static func load(path: String = configPath()) -> SignalsSettings {
        (try? BurinConfigFile.read(path: path, keyPath: [rootKey], defaultValue: Self())) ?? Self()
    }}
