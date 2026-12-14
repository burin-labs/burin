//
//  PermissionPolicyStore+WildcardGate.swift
//  BurinCore
//
//  The bc#6485 wildcard trust gate: which `allow` rules survive the layer
//  merge, given the configured level and the workspace's trust.
//
//  Split from the store because it is a policy question rather than a storage
//  one, and kept as a pure function over `(document, level, trust)` so it can
//  be reasoned about and tested without a store, a project root, or a disk.
//
//  Pure Foundation — no AppKit.
//

import Foundation

extension PermissionPolicyStore {
    /// Drop broad `allow` rules, when the level
    /// says this workspace may not honor them.
    ///
    /// This runs during the MERGE rather than at evaluation, and that placement
    /// is the whole point. The evaluation-time version of this filter was
    /// divergence F18: the IDE refused the rule locally while
    /// `harnApprovalPolicy` still shipped it to Harn, which globs `tool` with
    /// `any_glob_matches` and has no equivalent refusal — so the two surfaces
    /// returned opposite answers for the same document. A rule that must not
    /// take effect has to be *absent from the document*, not refused by one
    /// reader of it.
    ///
    /// Applied to the user layer, the only authored layer that can carry an
    /// `allow`: the workspace layer already strips every `allow` so a project
    /// cannot grant itself permissions. Only `allow` is gated — a wildcard
    /// `ask` is how prompt mode is built, and a wildcard `deny` only narrows,
    /// so gating either would let this setting *widen* access.
    static func gateWildcardAllows(
        _ document: [String: HarnValue],
        level: WildcardRuleLevel,
        workspaceIsTrusted: Bool
    ) -> [String: HarnValue] {
        guard !level.honorsWildcards(workspaceIsTrusted: workspaceIsTrusted) else {
            return document
        }
        guard let rules = document["rules"]?.asList else { return document }
        var gated = document
        gated["rules"] = .list(rules.filter { value in
            guard let rule = value.asDict,
                  rule["action"]?.asString == PermissionPolicyAction.allow.rawValue,
                  let match = rule["match"]?.asDict else {
                return true
            }
            return !isBroadAllowMatch(match)
        })
        return gated
    }

    /// Identity fields on a rule match — the ones that name *who* is being
    /// authorized. A wildcard here would let a single allow-rule auto-approve
    /// every tool / command / MCP server, so the gate above decides whether
    /// such a rule survives the merge. Location fields (`path`, `url`,
    /// `domain`) are deliberately absent: scoping a rule to a subtree is the
    /// normal way to write one.
    static let identityMatchFields: Set<String> = [
        "tool", "tool_kind", "command", "command_identity", "env_mode",
        "mcp_server", "mcp_tool", "method", "capability", "extension_id"
    ]

    /// An identity wildcard grants every tool in its remaining scope. An
    /// empty matcher or location-only universal globs provide no value scope
    /// for an allow rule, so they must be gated too.
    static func isBroadAllowMatch(_ match: [String: HarnValue]) -> Bool {
        var hasConstraint = false
        for (key, value) in match {
            if key == "repeat_count_gte" {
                if (value.asInt ?? 0) > 0 { hasConstraint = true }
                continue
            }
            let patterns: [String]
            if let single = value.stringValue {
                patterns = [single]
            } else {
                patterns = value.asList?.compactMap(\.stringValue) ?? []
            }
            let universal = patterns.contains { $0 == "*" || $0 == "**" || $0.isEmpty }
            if universal && identityMatchFields.contains(key) { return true }
            if !patterns.isEmpty && !universal { hasConstraint = true }
        }
        return !hasConstraint
    }
}
