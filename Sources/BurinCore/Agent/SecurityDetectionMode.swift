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
    /// Spotlight, plus Harn's built-in check for suspicious wording in untrusted
    /// content. A match also asks before a tool changes files. Shown as "Word check".
    case localMl = "local-ml"
    /// Disable prompt-injection defenses for the session.
    case off

    /// Stable wire string consumed by Harn's `security_policy(...)` builtin.
    public var harnMode: String { rawValue }

    /// UserDefaults key the GUI persists the selection under.
    public static let defaultsKey = "burin_securityDetectionMode"
}
