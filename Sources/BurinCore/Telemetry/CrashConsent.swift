//
//  CrashConsent.swift
//  BurinCore
//
//  Resolves whether the user has consented to crash reporting. The
//  default is OFF — every host must affirmatively opt in.
//
//  Resolution precedence:
//    1. `BURIN_CRASH_REPORTING` environment variable ("1"/"true"/"yes"
//       enable; "0"/"false"/"no" disable). Always wins so CI, eval
//       harnesses, and headless containers can override regardless of
//       any persisted preference.
//    2. `UserDefaults.standard.bool(forKey: "burin_crashReportingEnabled")`
//       — the IDE Settings toggle persists into this key. Available on
//       every Foundation platform, including Linux.
//    3. Default: disabled.
//

import Foundation

public enum CrashConsent {

    /// UserDefaults key surfaced by the IDE Settings toggle. Public so
    /// SettingsView can write to it directly without re-deriving it.
    public static let userDefaultsKey = "burin_crashReportingEnabled"

    /// Environment variable used by CLI / TUI / server / eval harness to
    /// enable crash reporting in headless contexts.
    public static let environmentVariable = "BURIN_CRASH_REPORTING"

    /// Compute current consent from env + UserDefaults. Pure (no side
    /// effects) so call sites can re-evaluate cheaply.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        if let configured = BurinEnvironmentFlag.parse(environment[environmentVariable]) {
            return configured
        }
        return userDefaults.bool(forKey: userDefaultsKey)
    }
}
