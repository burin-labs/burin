import Foundation

/// User-facing prompt-injection defense posture, projected into Harn's
/// `[security]` runtime policy (`std/security`).
///
/// The protection is on by default in the Harn runtime; this lets the user
/// choose a stronger posture or opt out. `nil` on `AgentPipelineConfig` means
/// "don't push a policy" — the runtime default (spotlight + trifecta gate +
/// MCP pinning) still applies.
public enum SecurityDetectionMode: String, Sendable, CaseIterable, Equatable {
    /// Frame untrusted external content as data and gate the lethal trifecta.
    case spotlight
    /// Spotlight, plus per-line datamarking of untrusted content.
    case strict
    /// Spotlight, plus an on-device classifier that scores untrusted content for
    /// injection. Uses the built-in heuristic by default; a model downloaded via
    /// `harn guard install` supersedes it when the build links the guard
    /// inference runtime. A flagged score also gates injection→write attacks.
    case localMl = "local-ml"
    /// Disable prompt-injection defenses for the session.
    case off

    /// Stable wire string consumed by Harn's `security_policy(...)` builtin.
    public var harnMode: String { rawValue }

    /// UserDefaults key the GUI persists the selection under.
    public static let defaultsKey = "burin_securityDetectionMode"

    /// UserDefaults key for the optional Harn guard catalog id used by
    /// `local-ml` mode.
    public static let guardModelDefaultsKey = "burin_securityGuardModel"
}
