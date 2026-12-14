//
//  PermissionPolicyStore+ModePolicy.swift
//  BurinCore
//
//  The built-in layers the store merges under the user's and the workspace's
//  own rules: the base posture, the approval-mode overlay, and the
//  untrusted-workspace read-only overlay.
//
//  Split from the store proper because these three are the semantic content of
//  an approval tier, and their Rust twins live in one file too
//  (`crates/burin-tui/permissions/src/permission_policy/builtin.rs`).
//

import Foundation

extension PermissionPolicyStore {
    /// The mutating half of Harn's side-effect ladder: every level at or above
    /// `workspace_write`, derived from the generated protocol projection rather
    /// than restated.
    ///
    /// bc#6485: this was three string literals — `workspace_write`,
    /// `process_exec`, `network` — so when `desktop_control` joined the ladder
    /// it was silently missing here, and an untrusted workspace did not gate
    /// desktop control in the IDE while the TUI (which derives from
    /// `MUTATING_SIDE_EFFECT_LEVELS`) did. Adding a fourth literal would
    /// reproduce the class the moment the ladder grows again; deriving from
    /// `HarnSideEffectLevel` cannot drift, because that enum is generated from
    /// Harn's own definition.
    ///
    /// `PermissionPolicyLadderTests` pins the derivation itself, so a generator
    /// change that dropped `workspaceWrite` would fail loudly instead of
    /// silently yielding an empty list (which would fail OPEN).
    static let mutatingSideEffectLevels: [String] =
        HarnSideEffectLevel.allCases
            .drop(while: { $0 != .workspaceWrite })
            .map(\.rawValue)

    /// The mutating levels `.autoEdit` still asks about: the mutating ladder
    /// minus writing inside the workspace.
    ///
    /// Derived, not restated, for the same reason as the list above: a new
    /// mutating level Harn adds must land in the ask set rather than be
    /// silently auto-approved. The Rust twin is
    /// `auto_edit_ask_side_effect_levels()`.
    static let autoEditAskSideEffectLevels: [String] =
        mutatingSideEffectLevels.filter { $0 != HarnSideEffectLevel.workspaceWrite.rawValue }

    /// The tools `.autoEdit` asks about by name, for tools whose side-effect
    /// annotation under-reports. Byte-for-byte the Rust `AUTO_EDIT_ASK_TOOLS`.
    static let autoEditAskTools: [String] = ["delete*", "move", "run", "web_*"]

    /// What `.autoEdit` runs without asking, stated rather than left to Harn's
    /// default-allow. Byte-for-byte the Rust
    /// `AUTO_EDIT_ALLOW_SIDE_EFFECT_LEVELS`.
    ///
    /// Keyed on the declared side effect and not on a list of tool names: a
    /// name list leaves the residue it was meant to close, because a tool
    /// nothing names, declaring `read_only` or `workspace_write`, matches no
    /// rule and Harn runs it under `default_allow`. An `edit` that arrives with
    /// an undeclared side effect does not match this and falls to the
    /// undeclared-ask rule instead.
    static let autoEditAllowSideEffectLevels: [String] = ["read_only", "workspace_write"]

    /// The `.autoEdit` layer, byte-for-byte the Rust `mode_policy` arm.
    ///
    /// Harn's evaluator takes the strongest candidate (deny > ask > allow),
    /// order-insensitively, so the order here is for reading only and a
    /// wildcard `ask` would outrank the allow rather than backstop it. The safe
    /// set is therefore stated positively, keyed on the declared side effect,
    /// and the residue is closed by the `none` rule: every tool reaching this
    /// policy carries a level from Harn's closed ladder, and `none` is the
    /// value an undeclared one carries (see
    /// `PermissionRequestContext.undeclaredSideEffectLevel`). Nothing this tier
    /// lets through reaches Harn's `default_allow`.
    static let autoEditRules: [HarnValue] = [
        PermissionPolicyRule(
            id: "mode-auto-edit-workspace-edits",
            action: .allow,
            match: PermissionPolicyMatch(fields: [
                "side_effect": .list(
                    PermissionPolicyStore.autoEditAllowSideEffectLevels.map { .string($0) }
                )
            ]),
            reason: "Approval mode reads and edits this workspace without asking.",
            source: "burin-approval-mode"
        ).harnValue,
        PermissionPolicyRule(
            id: "mode-auto-edit-undeclared-side-effect",
            action: .ask,
            match: PermissionPolicyMatch(fields: [
                "side_effect": .string(PermissionRequestContext.undeclaredSideEffectLevel)
            ]),
            reason: "Approval mode asks before a tool that declares no side effect, including tools an MCP server or a script registered at runtime.",
            source: "burin-approval-mode"
        ).harnValue,
        PermissionPolicyRule(
            id: "mode-auto-edit-side-effects",
            action: .ask,
            match: PermissionPolicyMatch(fields: [
                "side_effect": .list(
                    PermissionPolicyStore.autoEditAskSideEffectLevels.map { .string($0) }
                )
            ]),
            reason: "Approval mode edits this workspace without asking, and asks before commands, network access, and desktop control.",
            source: "burin-approval-mode"
        ).harnValue,
        PermissionPolicyRule(
            id: "mode-auto-edit-tools",
            action: .ask,
            match: PermissionPolicyMatch(fields: [
                "tool": .list(PermissionPolicyStore.autoEditAskTools.map { .string($0) })
            ]),
            reason: "Approval mode asks before commands, network tools, deletes, and moves.",
            source: "burin-approval-mode"
        ).harnValue
    ]

    func basePolicy() -> [String: HarnValue] {
        ["version": .int(1), "rules": .list([]), "allow_sensitive_paths": .bool(false)]
    }

    func modePolicy(_ mode: PermissionApprovalMode) -> [String: HarnValue] {
        switch mode {
        case .auto:
            return ["version": .int(1), "rules": .list([])]
        case .prompt:
            return [
                "version": .int(1),
                "rules": .list([
                    PermissionPolicyRule(
                        id: "mode-prompt-all",
                        action: .ask,
                        match: PermissionPolicyMatch(fields: ["tool": .string("*")]),
                        reason: "Approval mode prompts for every tool.",
                        source: "burin-approval-mode"
                    ).harnValue
                ])
            ]
        case .autoEdit:
            return ["version": .int(1), "rules": .list(Self.autoEditRules)]
        case .promptWrites:
            return [
                "version": .int(1),
                "rules": .list([
                    PermissionPolicyRule(
                        id: "mode-prompt-write-side-effects",
                        action: .ask,
                        match: PermissionPolicyMatch(fields: [
                            "side_effect": .list(
                                Self.mutatingSideEffectLevels.map { .string($0) }
                            )
                        ]),
                        reason: "Approval mode prompts before writes, commands, network, and desktop control.",
                        source: "burin-approval-mode"
                    ).harnValue,
                    // The tool-name belt-and-braces rule the TUI has always
                    // emitted for this tier and this surface never did. Adding
                    // it can only ever turn an allow into an ask, so the
                    // direction is safe, and it makes `modeRules` in the shared
                    // vocabulary fixture one column both surfaces answer
                    // identically instead of a Swift-only projection.
                    PermissionPolicyRule(
                        id: "mode-prompt-write-tools",
                        action: .ask,
                        match: PermissionPolicyMatch(fields: [
                            "tool": .list(
                                ["edit", "write*", "patch*", "delete*", "move", "run", "web_*"]
                                    .map { .string($0) }
                            )
                        ]),
                        reason: "Approval mode prompts before write-like tools.",
                        source: "burin-approval-mode"
                    ).harnValue
                ])
            ]
        }
    }

    func untrustedWorkspacePolicy(asksToTrust: Bool = false) -> [String: HarnValue] {
        guard !workspaceTrust.allowsProjectCapabilities else {
            return ["version": .int(1), "rules": .list([])]
        }
        return [
            "version": .int(1),
            "rules": .list([
                PermissionPolicyRule(
                    id: "workspace-untrusted-read-only",
                    action: asksToTrust ? .ask : .deny,
                    match: PermissionPolicyMatch(fields: [
                        "side_effect": .list(
                            Self.mutatingSideEffectLevels.map { .string($0) }
                        )
                    ]),
                    reason: "Workspace is untrusted; trust this folder before writes, commands, network access, or desktop control.",
                    source: Self.untrustedWorkspaceRuleSource
                ).harnValue
            ])
        ]
    }
}
