//
//  SmartEscalationArming.swift
//  BurinApp
//
//  Whether a turn arms Harn's cheap-to-frontier escalation ladder, which is
//  what decides how many provider credentials the host has to declare.
//

import Foundation
import BurinCore

/// Whether Harn's cheap-to-frontier verification-escalation ladder can fire.
///
/// Harn owns the decision: `pipelines/lib/runtime/smart-escalation.harn`
/// (`smart_escalation_enabled`) resolving through
/// `pipelines/lib/host/feature-flags.harn` (`stop_policy_resolved_variant`,
/// `escalation_target_configured`). Burin mirrors the condition for exactly one
/// purpose — sizing the credential set it declares when the session starts.
///
/// It has to be sized up front. An armed ladder may switch to any hosted
/// catalog provider that has a usable key, and Harn reads "usable" from the ACP
/// session environment grant, which is fixed at `session/new` and cannot be
/// widened mid-session. So every candidate has to be declared before the first
/// token, and declaring one means staging a keychain item — one system
/// authorization dialog apiece the first time a build touches them. Paying that
/// for the whole catalog when the ladder is off buys nothing and costs the user
/// a run of dialogs in front of a frozen window (bc#6609).
///
/// The mirror is deliberately biased toward arming: anything this cannot prove
/// is off resolves to armed, so a configuration it does not anticipate loses
/// cheapness rather than losing escalation.
enum SmartEscalationArming {
    static let stopPolicyFlagKey = "agent.stop_policy"
    static let escalatingStopPolicyVariant = "escalate_single"
    static let environmentSwitchKey = "BURIN_SMART_ESCALATION"

    static func isArmed(
        smartModelID: String?,
        featureFlags: FeatureFlags = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        // `stop_policy_resolved_variant`: an explicitly set variant always
        // wins, including an explicit `off` ablation arm.
        let explicitStopPolicy = featureFlags
            .variant(stopPolicyFlagKey, fallback: "")
            .variant
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitStopPolicy.isEmpty {
            return explicitStopPolicy == escalatingStopPolicyVariant
        }
        // With no explicit flag, a configured target is what defaults the stop
        // policy to `escalate_single`.
        if isTruthy(environment[environmentSwitchKey]) {
            return true
        }
        return smartModelID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
    }

    /// Matches `smart_escalation_env_truthy`: `1`/`true`/`yes`/`on`, case- and
    /// whitespace-insensitive.
    private static func isTruthy(_ raw: String?) -> Bool {
        let normalized = (raw ?? "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
        return ["1", "true", "yes", "on"].contains(normalized)
    }
}
