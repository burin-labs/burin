import Foundation
import BurinCore

/// Storage + helpers for the end-of-turn "sitrep" feature backed by
/// `std/agent/sitrep` in Harn v0.8.42+. The IDE/TUI calls
/// `agent/sitrep` after each agent loop finishes to render a muted
/// 3-line CURRENT STATE / WORK DONE / NEXT ACTION card under the
/// completed turn.
///
/// The helper here owns the UserDefaults keys and tiny accessors so
/// other surfaces (SettingsView, ConversationManager, IDEAgentDelegate)
/// don't sprinkle raw `forKey:` strings.
public enum SitrepSettings {
    /// Master on/off toggle. Defaults to `true` — the sitrep box
    /// appears unless the user explicitly disables it. The Harn-side
    /// `agent_sitrep` helper degrades cleanly when no provider has
    /// credentials, so the toggle gates the call site rather than
    /// trying to predict provider availability.
    public static let enabledDefaultsKey = "burin_sitrepEnabled"

    /// Audience tag passed through to `agent_sitrep` via the
    /// `audience` opts field. The helper uses it as a tone hint in
    /// the user prompt. Defaults to `"ide"`; the TUI sets this to
    /// `"tui"` when invoking the same pipeline.
    public static let audienceDefaultsKey = "burin_sitrepAudience"

    public static func enabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    public static func audience(defaults: UserDefaults = .standard) -> String {
        let raw = defaults.string(forKey: audienceDefaultsKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return raw.isEmpty ? "ide" : raw
    }

    /// Output-token cap to pass through to `agent_sitrep`. The
    /// stdlib default is 400; the IDE keeps that, the TUI clamps
    /// shorter (200) to fit a compact ephemeral box.
    public static func maxTokens(for audience: String) -> Int {
        switch audience {
        case "tui", "compact":
            return 200
        default:
            return 400
        }
    }
}

/// Decoded shape of the JSON envelope `agent/sitrep` returns. Field
/// names mirror the Harn-side dict so we can decode without a
/// per-field mapping table.
public struct SitrepCard: Codable, Equatable, Sendable {
    public let summary: String
    public let lines: [String]
    public let providerUsed: String?
    public let modelUsed: String?
    public let skipped: Bool
    public let reason: String?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case summary, lines, providerUsed, modelUsed, skipped, reason
    }

    /// True when the helper found a provider and produced a real
    /// summary. Convenience for view code that wants to render the
    /// 3-line layout vs. a single muted "unavailable" string.
    public var hasResult: Bool {
        !skipped && !summary.isEmpty
    }

    /// Display copy when the helper bailed (no provider credentials,
    /// empty transcript, etc.). View code routes this through the
    /// same muted card so the user sees *why* the sitrep is absent
    /// rather than silence.
    public var unavailableMessage: String {
        switch reason {
        case "no_available_provider":
            return "Sitrep unavailable — no LLM provider key configured."
        case "empty_transcript":
            return "Sitrep unavailable — empty transcript."
        case "no_transcript":
            return "Sitrep unavailable — host did not pass a transcript."
        default:
            return "Sitrep unavailable."
        }
    }
}
