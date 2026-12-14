// ---- built-in policies ------------------------------------------------------

// Projected from the generated protocol contract. Engine tests also compare
// these levels with the actual linked Harn evaluator, including named rules.
include!("side_effect_levels_generated.rs");

/// Whether `level` is a level Harn's ladder actually declares.
pub fn is_side_effect_level(level: &str) -> bool {
    SIDE_EFFECT_LEVELS.contains(&level)
}

/// The mutating levels [`ApprovalMode::AutoEdit`] still asks about: everything
/// on Harn's mutating ladder except writing inside the workspace.
///
/// Derived from [`MUTATING_SIDE_EFFECT_LEVELS`] rather than restated, so a new
/// mutating level Harn adds lands in the ask set by default instead of being
/// silently auto-approved by an out-of-date literal. `auto_edit_ask_levels_are_
/// the_mutating_ladder_minus_workspace_write` pins the direction.
pub fn auto_edit_ask_side_effect_levels() -> Vec<&'static str> {
    MUTATING_SIDE_EFFECT_LEVELS
        .iter()
        .copied()
        .filter(|level| *level != "workspace_write")
        .collect()
}

/// The tools [`ApprovalMode::AutoEdit`] asks about by name.
///
/// The side-effect rule is the semantic one; this is the belt-and-braces list
/// for tools whose annotation under-reports. It is deliberately the
/// `PromptWrites` tool list minus the edit-shaped entries (`edit`, `write*`,
/// `patch*`) and plus nothing: deleting and moving are destructive even inside
/// a trusted workspace, so they keep asking.
const AUTO_EDIT_ASK_TOOLS: &[&str] = &["delete*", "move", "run", "web_*"];

/// What [`ApprovalMode::AutoEdit`] runs without asking, stated rather than left
/// to Harn's default-allow: reading, and writing inside the workspace.
///
/// This is keyed on the DECLARED side effect and not on a list of tool names,
/// because the side effect is the semantic fact and the name is a heuristic. A
/// name list leaves the same residue it was meant to close: a tool nothing
/// names, declaring `read_only` or `workspace_write`, matches no rule and Harn
/// runs it under `default_allow`. Keying on the level means every tool this
/// tier lets through carries a matched rule id — the difference between "the
/// product decided this" and "nothing spoke".
///
/// It widens nothing. Those tools already ran; they just ran unattributed.
/// `none` is not on this list, so an undeclared tool still falls to the
/// undeclared-ask rule even when it borrows a safe NAME like `edit`, and the
/// ask rules outrank this one because Harn takes the strongest candidate.
const AUTO_EDIT_ALLOW_SIDE_EFFECT_LEVELS: &[&str] = &["read_only", "workspace_write"];

fn mutating_side_effect_levels() -> MatchValue {
    MatchValue::Many(
        MUTATING_SIDE_EFFECT_LEVELS
            .iter()
            .map(|level| (*level).to_string())
            .collect(),
    )
}

fn base_policy() -> PolicyDocument {
    PolicyDocument {
        allow_sensitive_paths: Some(false),
        ..Default::default()
    }
}

/// The rules one approval mode contributes to the merge, for a reader that
/// needs to compare a build's mode layer against the shared cross-surface
/// vocabulary fixture.
///
/// Exposed rather than duplicated so the fixture's `modeRules` column is
/// checked against what this build actually emits, not against a second copy
/// of the list.
pub fn mode_policy_rules(mode: ApprovalMode) -> Vec<Rule> {
    mode_policy(mode).rules
}

fn mode_policy(mode: ApprovalMode) -> PolicyDocument {
    match mode {
        ApprovalMode::Prompt => {
            let mut r#match = RuleMatch::default();
            r#match.set("tool", MatchValue::One("*".to_string()));
            PolicyDocument {
                rules: vec![Rule {
                    id: "mode-prompt-all".to_string(),
                    action: Action::Ask,
                    r#match,
                    reason: Some("TUI approval mode prompts for every tool.".to_string()),
                    source: Some("burin-approval-mode".to_string()),
                    created_at: None,
                    approval_memory_family: None,
                }],
                ..Default::default()
            }
        }
        ApprovalMode::PromptWrites => {
            let mut side = RuleMatch::default();
            side.set("side_effect", mutating_side_effect_levels());
            let mut tools = RuleMatch::default();
            tools.set(
                "tool",
                MatchValue::Many(vec![
                    "edit".to_string(),
                    "write*".to_string(),
                    "patch*".to_string(),
                    "delete*".to_string(),
                    "move".to_string(),
                    "run".to_string(),
                    "web_*".to_string(),
                ]),
            );
            PolicyDocument {
                rules: vec![
                    Rule {
                        id: "mode-prompt-write-side-effects".to_string(),
                        action: Action::Ask,
                        r#match: side,
                        reason: Some(
                            "TUI approval mode prompts before writes, commands, network tools, and desktop control."
                                .to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                    Rule {
                        id: "mode-prompt-write-tools".to_string(),
                        action: Action::Ask,
                        r#match: tools,
                        reason: Some(
                            "TUI approval mode prompts before write-like tools.".to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                ],
                ..Default::default()
            }
        }
        ApprovalMode::AutoEdit => {
            let mut side = RuleMatch::default();
            side.set(
                "side_effect",
                MatchValue::Many(
                    auto_edit_ask_side_effect_levels()
                        .into_iter()
                        .map(str::to_string)
                        .collect(),
                ),
            );
            let mut tools = RuleMatch::default();
            tools.set(
                "tool",
                MatchValue::Many(
                    AUTO_EDIT_ASK_TOOLS
                        .iter()
                        .map(|tool| (*tool).to_string())
                        .collect(),
                ),
            );
            let mut allow = RuleMatch::default();
            allow.set(
                "side_effect",
                MatchValue::Many(
                    AUTO_EDIT_ALLOW_SIDE_EFFECT_LEVELS
                        .iter()
                        .map(|level| (*level).to_string())
                        .collect(),
                ),
            );
            let mut undeclared = RuleMatch::default();
            undeclared.set(
                "side_effect",
                MatchValue::One(UNDECLARED_SIDE_EFFECT_LEVEL.to_string()),
            );
            // Harn's evaluator takes the STRONGEST candidate (deny > ask >
            // allow), order-insensitively, so the ordering here is for reading
            // only and a wildcard `ask` would outrank the allow below rather
            // than backstop it. The safe set is therefore stated positively and
            // the residue is closed by the `none` rule instead: every tool
            // reaching this policy carries a side effect from Harn's closed
            // ladder, and `none` is the value an undeclared one carries.
            PolicyDocument {
                rules: vec![
                    Rule {
                        id: "mode-auto-edit-workspace-edits".to_string(),
                        action: Action::Allow,
                        r#match: allow,
                        reason: Some(
                            "Approval mode reads and edits this workspace without asking."
                                .to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                    Rule {
                        id: "mode-auto-edit-undeclared-side-effect".to_string(),
                        action: Action::Ask,
                        r#match: undeclared,
                        reason: Some(
                            "Approval mode asks before a tool that declares no side effect, including tools an MCP server or a script registered at runtime."
                                .to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                    Rule {
                        id: "mode-auto-edit-side-effects".to_string(),
                        action: Action::Ask,
                        r#match: side,
                        reason: Some(
                            "Approval mode edits this workspace without asking, and asks before commands, network access, and desktop control."
                                .to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                    Rule {
                        id: "mode-auto-edit-tools".to_string(),
                        action: Action::Ask,
                        r#match: tools,
                        reason: Some(
                            "Approval mode asks before commands, network tools, deletes, and moves."
                                .to_string(),
                        ),
                        source: Some("burin-approval-mode".to_string()),
                        created_at: None,
                        approval_memory_family: None,
                    },
                ],
                ..Default::default()
            }
        }
        ApprovalMode::Auto => PolicyDocument::default(),
    }
}

fn trusted_workspace_policy(mut doc: PolicyDocument) -> PolicyDocument {
    doc.rules.retain(|rule| rule.action != Action::Allow);
    doc.auto_approve = None;
    doc.write_path_allowlist = None;
    doc.external_roots = None;
    doc.allow_external_paths = None;
    doc.allow_sensitive_paths = None;
    if doc.repeat_action == Some(Action::Allow) {
        doc.repeat_action = None;
        doc.repeat_limit = None;
    }
    normalize_document(&doc.to_json())
}

/// The id of the deny rule an untrusted workspace injects.
///
/// Public because a surface that wants to *tell* the user they are read-only
/// has to ask the same question the evaluator answers. Anything else is a
/// second opinion: a banner derived from the ledger alone would keep claiming
/// "read-only" after a future change makes the overlay conditional, and would
/// stay silent if the overlay started applying for a reason the ledger does not
/// record.
pub const UNTRUSTED_WORKSPACE_RULE_ID: &str = "workspace-untrusted-read-only";

/// The layer that authors [`UNTRUSTED_WORKSPACE_RULE_ID`]. Rule ids in the user
/// and workspace layers are author-controlled, so the id alone does not say the
/// trust overlay wrote a rule; only the overlay stamps this source.
pub const UNTRUSTED_WORKSPACE_RULE_SOURCE: &str = "burin-workspace-trust";

/// What the wire projection stamps on that rule's `approval.metadata.authority`,
/// so the pipeline can tell the overlay from a rule that reuses its id.
pub const WORKSPACE_TRUST_AUTHORITY: &str = "workspace_trust";

/// True when workspace trust holds `project_root` read-only.
///
/// Asks the builtin trust overlay — the layer that owns this decision — rather
/// than scanning the merged effective document for [`UNTRUSTED_WORKSPACE_RULE_ID`].
/// Rule ids in the user and workspace layers are author-controlled, so a rule
/// that merely borrows the builtin id would otherwise make a trusted workspace
/// report read-only and send its owner to `/trust` for a folder they already
/// trusted.
///
/// Still a read of the decision rather than of the ledger: it resolves trust the
/// way [`build_effective_policy`] does and then asks the overlay builder what
/// that trust produces, so a future change making the overlay conditional is
/// followed here instead of contradicted.
pub fn workspace_trust_denies_mutations(project_root: &str, explicit: Option<TrustLevel>) -> bool {
    let trust = effective_workspace_trust(project_root, explicit);
    untrusted_workspace_policy(trust)
        .rules
        .iter()
        .any(|rule| rule.id == UNTRUSTED_WORKSPACE_RULE_ID && rule.action == Action::Deny)
}

/// Turn the untrusted-workspace refusal into a question (bc#8953).
///
/// A deny is a dead end mid-turn. It never raises a permission request, so the
/// per-request seam — the only place that rebuilds this document from the
/// ledger on every call — is never reached, and a grant given while a turn is
/// running cannot reach that turn at all: its policy was projected once at the
/// start and is frozen for its life. The person trusts the folder, the agent
/// goes on asking to be trusted, and the turn ends unverified.
///
/// As an `ask` the same rule raises a request that the surface answers per
/// call, so the grant is recorded and the call proceeds.
///
/// THE CALLER OWNS WHETHER THIS IS SAFE. It is applied to a projection, never
/// to what the user has saved, and only where a person answers approvals. A
/// headless run cannot answer an `ask` at all, which would be a refusal with
/// worse wording than the one it replaced, and an answer-everything-yes
/// resolver would silently grant an untrusted workspace every mutating call it
/// makes.
pub fn raise_untrusted_workspace_to_ask(document: &mut PolicyDocument) {
    for rule in &mut document.rules {
        if rule.id == UNTRUSTED_WORKSPACE_RULE_ID
            && rule.source.as_deref() == Some(UNTRUSTED_WORKSPACE_RULE_SOURCE)
            && rule.action == Action::Deny
        {
            rule.action = Action::Ask;
        }
    }
}

fn untrusted_workspace_policy(trust: TrustLevel) -> PolicyDocument {
    if trust == TrustLevel::Trusted {
        return PolicyDocument::default();
    }
    let mut rule_match = RuleMatch::default();
    rule_match.set("side_effect", mutating_side_effect_levels());
    PolicyDocument {
        rules: vec![Rule {
            id: UNTRUSTED_WORKSPACE_RULE_ID.to_string(),
            action: Action::Deny,
            r#match: rule_match,
            reason: Some(
                "Workspace is untrusted; trust this folder before writes, commands, network access, or desktop control."
                    .to_string(),
            ),
            source: Some(UNTRUSTED_WORKSPACE_RULE_SOURCE.to_string()),
            created_at: None,
            approval_memory_family: None,
        }],
        ..Default::default()
    }
}

/// The id of the refusals a data-only workspace injects.
pub const DATA_ONLY_WORKSPACE_RULE_ID: &str = "workspace-data-only";

/// The layer that authors [`DATA_ONLY_WORKSPACE_RULE_ID`].
pub const DATA_ONLY_WORKSPACE_RULE_SOURCE: &str = "burin-workspace-authority";

/// What a data-only workspace refuses, as Harn policy rather than prompt text.
///
/// Every command, network, and desktop-control call by side effect, and every
/// call whose kind edits, deletes, moves, executes, or fetches, whatever side
/// effect it declares. `dispatch` and the `dashboard_*` writers are refused by
/// name, while review mode's `emit_review` may write its receipt to the path
/// the host named. A broad workspace-write deny would also refuse that receipt
/// because Harn resolves overlapping rules to the strongest action.
fn data_only_workspace_policy() -> PolicyDocument {
    let rule = |suffix: &str, key: &str, values: &[&str], reason: &str| {
        let mut rule_match = RuleMatch::default();
        rule_match.set(
            key,
            MatchValue::Many(values.iter().map(|value| (*value).to_string()).collect()),
        );
        Rule {
            id: format!("{DATA_ONLY_WORKSPACE_RULE_ID}-{suffix}"),
            action: Action::Deny,
            r#match: rule_match,
            reason: Some(reason.to_string()),
            source: Some(DATA_ONLY_WORKSPACE_RULE_SOURCE.to_string()),
            created_at: None,
            approval_memory_family: None,
        }
    };
    PolicyDocument {
        rules: vec![
            rule(
                "side-effect",
                "side_effect",
                &auto_edit_ask_side_effect_levels(),
                "This workspace is read as data; commands, network access, and desktop control are refused.",
            ),
            rule(
                "tool-kind",
                "tool_kind",
                &["edit", "delete", "move", "execute", "fetch"],
                "This workspace is read as data; edits and command or fetch tools are refused.",
            ),
            rule(
                "delegated-write",
                "tool",
                &["dispatch", "dashboard_*"],
                "This workspace is read as data; child agents and dashboard changes are refused.",
            ),
        ],
        ..Default::default()
    }
}

/// The effective policy for a data-only workspace, from the user layer alone.
///
/// No workspace document is read and the user layer's wildcard allows are
/// gated as for an untrusted folder. The data-only overlay takes the untrusted
/// overlay's place; nothing a user or mode rule allows can lift it, because a
/// deny is the strongest action Harn resolves.
pub fn effective_data_only_policy_from_layers(
    user: &PolicyDocument,
    approval_mode: ApprovalMode,
    wildcard_rules: WildcardRuleLevel,
) -> PolicyDocument {
    merge_policies(&[
        base_policy(),
        data_only_workspace_policy(),
        mode_policy(approval_mode),
        gate_wildcard_allows(
            without_trust_overlay_source(user.clone()),
            wildcard_rules,
            TrustLevel::Untrusted,
        ),
    ])
}

/// Only the trust overlay may carry [`UNTRUSTED_WORKSPACE_RULE_SOURCE`]; an
/// authored rule that claims it would otherwise pass as the overlay (#12386).
fn without_trust_overlay_source(mut document: PolicyDocument) -> PolicyDocument {
    for rule in &mut document.rules {
        if rule.source.as_deref() == Some(UNTRUSTED_WORKSPACE_RULE_SOURCE) {
            rule.source = None;
        }
    }
    document
}

/// The pure half of `build_effective_policy`: layer order, workspace-trust
/// filtering, and merge, with no filesystem or environment input.
///
/// Split out so the cross-surface decision-parity corpus (bc#6485) can drive
/// the real layering from in-memory documents. Reaching it through
/// `build_effective_policy` would mean pointing `BURIN_PERMISSION_POLICY_USER_PATH`
/// at a scratch file, and a process-global env var is not safe to set from a
/// test that runs alongside others in the same binary.
pub fn effective_policy_from_layers(
    user: &PolicyDocument,
    workspace: &PolicyDocument,
    approval_mode: ApprovalMode,
    trust: TrustLevel,
    wildcard_rules: WildcardRuleLevel,
) -> PolicyDocument {
    let workspace = if trust == TrustLevel::Trusted {
        trusted_workspace_policy(without_trust_overlay_source(workspace.clone()))
    } else {
        PolicyDocument::default()
    };
    let mut merged = merge_policies(&[
        base_policy(),
        untrusted_workspace_policy(trust),
        mode_policy(approval_mode),
        gate_wildcard_allows(without_trust_overlay_source(user.clone()), wildcard_rules, trust),
        workspace,
    ]);
    apply_external_read_roots(&mut merged);
    merged
}

/// Drop the `allow` rules that reach everything, when the level says this
/// workspace may not honor them.
///
/// Applied to the user layer, which is the only authored layer that can carry
/// an `allow` at all: [`trusted_workspace_policy`] already strips every `allow`
/// from a trusted workspace document, and an untrusted one is discarded whole,
/// so a project still cannot grant itself permissions either way.
///
/// Only `allow` is gated. A wildcard `ask` is how prompt mode is built
/// (`mode-prompt-all` is literally `tool: "*"`), and a wildcard `deny` only ever
/// narrows — gating either would let this setting *widen* access, which no
/// level may do.
///
/// The rule is dropped here, during the merge, rather than filtered at the
/// injection boundary. Harn short-circuits `allow` inside the VM and never asks
/// the host about one, so a rule that must not take effect has to be absent
/// from the document rather than refused by one reader of it. That also keeps
/// Harn's evaluator, `permissions list`, `permissions explain`, and the IDE's
/// projection looking at the same document, so they cannot disagree.
fn gate_wildcard_allows(
    mut doc: PolicyDocument,
    level: WildcardRuleLevel,
    trust: TrustLevel,
) -> PolicyDocument {
    let honored = match level {
        WildcardRuleLevel::Always => true,
        WildcardRuleLevel::TrustedOnly => trust == TrustLevel::Trusted,
        WildcardRuleLevel::Never => false,
    };
    if honored {
        return doc;
    }
    doc.rules
        .retain(|rule| rule.action != Action::Allow || !rule.r#match.is_broad_allow_match());
    doc
}

fn merge_policies(docs: &[PolicyDocument]) -> PolicyDocument {
    let mut merged = PolicyDocument::default();
    for doc in docs {
        merged.rules.extend(doc.rules.iter().cloned());
        merged.auto_approve = merge_strings(&merged.auto_approve, &doc.auto_approve);
        merged.auto_deny = merge_strings(&merged.auto_deny, &doc.auto_deny);
        merged.require_approval = merge_strings(&merged.require_approval, &doc.require_approval);
        merged.write_path_allowlist =
            merge_strings(&merged.write_path_allowlist, &doc.write_path_allowlist);
        merged.external_roots = merge_strings(&merged.external_roots, &doc.external_roots);
        merged.allow_external_paths = Some(
            merged.allow_external_paths.unwrap_or(false)
                || doc.allow_external_paths.unwrap_or(false),
        );
        merged.allow_sensitive_paths = Some(
            merged.allow_sensitive_paths.unwrap_or(false)
                || doc.allow_sensitive_paths.unwrap_or(false),
        );
        if doc.repeat_limit.is_some() {
            merged.repeat_limit = doc.repeat_limit;
        }
        if doc.repeat_action.is_some() {
            merged.repeat_action = doc.repeat_action;
        }
    }
    // The TS `||` collapses falsey booleans to `undefined` via normalization
    // (a `false` boolean survives, but the merge always produces a concrete
    // boolean). normalize keeps the concrete value.
    normalize_document(&merged.to_json())
}

fn merge_strings(left: &Option<Vec<String>>, right: &Option<Vec<String>>) -> Option<Vec<String>> {
    let mut seen: Vec<String> = Vec::new();
    for values in [left, right].into_iter().flatten() {
        for value in values {
            if !seen.contains(value) {
                seen.push(value.clone());
            }
        }
    }
    if seen.is_empty() {
        None
    } else {
        Some(seen)
    }
}

#[cfg(test)]
mod builtin_policy_tests {
    use super::*;

    #[test]
    fn portable_approval_memory_rejects_forged_scope_and_traversal_on_load() {
        let family = format!("sha256:{}", "a".repeat(64));
        let valid = json!({
            "version": 1,
            "rules": [{
                "id": "portable",
                "action": "allow",
                "match": {"tool": "fs_write", "path": "src/report[2024]*.md"},
                "source": "burin-approval-memory",
                "approval_memory_family": family
            }]
        });
        assert!(parse_persisted_policy(&valid).is_ok());
        for invalid in [
            json!("../secret"),
            json!("src/../../secret"),
            json!("/absolute/secret"),
        ] {
            let mut forged = valid.clone();
            forged["rules"][0]["match"]["path"] = invalid;
            assert!(parse_persisted_policy(&forged).is_err());
        }
        let mut forged = valid.clone();
        forged["rules"][0]["source"] = json!("user-authored");
        assert!(parse_persisted_policy(&forged).is_err());
        let mut forged = valid;
        forged["rules"][0]["match"]["command"] = json!("*");
        assert!(parse_persisted_policy(&forged).is_err());
    }

    fn rule(id: &str, action: Action, key: &str, value: &str) -> Rule {
        let mut r#match = RuleMatch::default();
        r#match.set(key, MatchValue::One(value.to_string()));
        Rule {
            id: id.to_string(),
            action,
            r#match,
            reason: None,
            source: None,
            created_at: None,
            approval_memory_family: None,
        }
    }

    // ---- wildcard trust gate ------------------------------------------------

    fn user_doc(rules: Vec<Rule>) -> PolicyDocument {
        PolicyDocument {
            rules,
            ..Default::default()
        }
    }

    fn merged_rule_ids(
        user: &PolicyDocument,
        trust: TrustLevel,
        level: WildcardRuleLevel,
    ) -> Vec<String> {
        effective_policy_from_layers(
            user,
            &PolicyDocument::default(),
            ApprovalMode::Auto,
            trust,
            level,
        )
        .rules
        .iter()
        .map(|rule| rule.id.clone())
        .collect()
    }

    /// The whole point of an ordered level is that the three values are three
    /// different postures. If any two produced the same document in both trust
    /// arms, the domain would be carrying a distinction the merge does not make.
    #[test]
    fn each_level_produces_a_different_merged_document() {
        let user = user_doc(vec![
            rule("allow-star", Action::Allow, "tool", "*"),
            rule("allow-edit", Action::Allow, "tool", "edit"),
        ]);

        let untrusted: Vec<Vec<String>> = [
            WildcardRuleLevel::Never,
            WildcardRuleLevel::TrustedOnly,
            WildcardRuleLevel::Always,
        ]
        .into_iter()
        .map(|level| merged_rule_ids(&user, TrustLevel::Untrusted, level))
        .collect();

        assert!(
            !untrusted[0].contains(&"allow-star".to_string()),
            "never must drop the wildcard in an untrusted workspace"
        );
        assert!(
            !untrusted[1].contains(&"allow-star".to_string()),
            "trustedOnly must drop the wildcard in an untrusted workspace"
        );
        assert!(
            untrusted[2].contains(&"allow-star".to_string()),
            "always must keep the wildcard even in an untrusted workspace"
        );

        let trusted_never = merged_rule_ids(&user, TrustLevel::Trusted, WildcardRuleLevel::Never);
        let trusted_only =
            merged_rule_ids(&user, TrustLevel::Trusted, WildcardRuleLevel::TrustedOnly);
        assert!(
            !trusted_never.contains(&"allow-star".to_string()),
            "never means never, trusted workspace included"
        );
        assert!(
            trusted_only.contains(&"allow-star".to_string()),
            "trustedOnly must honor the wildcard in a trusted workspace"
        );
    }

    /// The falsifier for the middle level. `trustedOnly` that behaved like
    /// `always` everywhere, or like `never` everywhere, would pass a test that
    /// only checked one trust arm — so pin that the two levels agree in the
    /// trusted arm and disagree in the untrusted one, which is the only shape
    /// that means what the level claims.
    #[test]
    fn trusted_only_differs_from_always_exactly_in_the_untrusted_arm() {
        let user = user_doc(vec![rule("allow-star", Action::Allow, "tool", "*")]);

        assert_eq!(
            merged_rule_ids(&user, TrustLevel::Trusted, WildcardRuleLevel::TrustedOnly),
            merged_rule_ids(&user, TrustLevel::Trusted, WildcardRuleLevel::Always),
            "the two levels must be indistinguishable in a trusted workspace"
        );
        assert_ne!(
            merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::TrustedOnly),
            merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::Always),
            "the two levels must diverge in an untrusted workspace"
        );
    }

    /// The gate may only ever narrow. Gating `ask` would break prompt mode,
    /// whose built-in rule is literally `tool: "*"`; gating `deny` would let
    /// this setting widen access.
    #[test]
    fn the_gate_never_touches_a_wildcard_ask_or_deny() {
        let user = user_doc(vec![
            rule("ask-everything", Action::Ask, "tool", "*"),
            rule("deny-everything", Action::Deny, "tool", "*"),
        ]);
        let ids = merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::Never);
        assert!(ids.contains(&"ask-everything".to_string()));
        assert!(ids.contains(&"deny-everything".to_string()));

        // Prompt mode's own wildcard ask survives the strictest level.
        let prompt = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            ApprovalMode::Prompt,
            TrustLevel::Untrusted,
            WildcardRuleLevel::Never,
        );
        assert!(
            prompt
                .rules
                .iter()
                .any(|rule| rule.id == "mode-prompt-all" && rule.action == Action::Ask),
            "gating the mode layer would silently disable prompt mode"
        );
    }

    /// Over-dropping is the other failure direction: a rule that narrows on any
    /// dimension is not a wildcard and must survive the strictest level.
    #[test]
    fn a_narrow_allow_survives_the_strictest_level() {
        let user = user_doc(vec![
            rule("allow-edit", Action::Allow, "tool", "edit"),
            rule("allow-write-paths", Action::Allow, "path", "src/**"),
            rule("allow-star-prefix", Action::Allow, "tool", "web_*"),
        ]);
        let ids = merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::Never);
        for id in ["allow-edit", "allow-write-paths", "allow-star-prefix"] {
            assert!(ids.contains(&id.to_string()), "{id} is not a wildcard");
        }
    }

    #[test]
    fn broad_allows_are_removed_from_the_merged_policy() {
        let mut empty = rule("allow-empty", Action::Allow, "tool", "run");
        empty.r#match = RuleMatch::default();
        let user = user_doc(vec![
            empty,
            rule("allow-path-star", Action::Allow, "path", "*"),
            rule("allow-src", Action::Allow, "path", "src/**"),
            rule("ask-all", Action::Ask, "tool", "*"),
        ]);
        let strict = merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::Never);
        assert!(!strict.contains(&"allow-empty".to_string()));
        assert!(!strict.contains(&"allow-path-star".to_string()));
        assert!(strict.contains(&"allow-src".to_string()));
        assert!(strict.contains(&"ask-all".to_string()));
        let permissive = merged_rule_ids(&user, TrustLevel::Untrusted, WildcardRuleLevel::Always);
        assert!(permissive.contains(&"allow-empty".to_string()));
        assert!(permissive.contains(&"allow-path-star".to_string()));
    }

    /// The predicate must stay the Rust twin of
    /// `PermissionPolicyStore.isBroadAllowMatch`. Each arm here is a
    /// case where the two could plausibly drift.
    #[test]
    fn the_predicate_mirrors_the_swift_identity_field_definition() {
        for pattern in ["*", "**", ""] {
            let mut identity = RuleMatch::default();
            identity.set("tool", MatchValue::One(pattern.to_string()));
            assert!(
                identity.is_broad_allow_match(),
                "Swift treats {pattern:?} on an identity field as a wildcard"
            );
        }

        let mut any_of = RuleMatch::default();
        any_of.set(
            "tool",
            MatchValue::Many(vec!["edit".to_string(), "*".to_string()]),
        );
        assert!(
            any_of.is_broad_allow_match(),
            "one universal pattern anywhere in the list is enough"
        );

        // A narrowed location does NOT rescue a wildcarded identity: the rule
        // still auto-approves every tool inside that subtree.
        let mut scoped = RuleMatch::default();
        scoped.set("tool", MatchValue::One("*".to_string()));
        scoped.set("path", MatchValue::One("src/**".to_string()));
        assert!(scoped.is_broad_allow_match());

        // Universal location globs alone do not narrow a rule.
        let mut location_only = RuleMatch::default();
        location_only.set("path", MatchValue::One("*".to_string()));
        location_only.set("url", MatchValue::One("**".to_string()));
        assert!(
            location_only.is_broad_allow_match(),
            "universal path/url globs cannot protect a blanket allow"
        );

        let mut narrow = RuleMatch::default();
        narrow.set("tool", MatchValue::One("web_*".to_string()));
        assert!(
            !narrow.is_broad_allow_match(),
            "a prefix glob names a family, not everything"
        );

        assert!(
            RuleMatch::default().is_broad_allow_match(),
            "an empty match grants every tool and must be gated"
        );
        let mut path_only = RuleMatch::default();
        path_only.set("path", MatchValue::One("src/**".to_string()));
        assert!(!path_only.is_broad_allow_match());
        let mut tool_and_path = RuleMatch::default();
        tool_and_path.set("tool", MatchValue::One("edit".to_string()));
        tool_and_path.set("path", MatchValue::One("*".to_string()));
        assert!(!tool_and_path.is_broad_allow_match());
    }

    /// The direction check for the derived ask set. A totality gate ("the list
    /// is non-empty", "every level is classified") passes green when a level is
    /// classified BACKWARDS, which is the failure that would silently
    /// auto-approve, say, `process_exec`. So pin both halves: exactly
    /// `workspace_write` leaves, and nothing else does.
    #[test]
    fn auto_edit_ask_levels_are_the_mutating_ladder_minus_workspace_write() {
        let ask = auto_edit_ask_side_effect_levels();
        let dropped: Vec<&str> = MUTATING_SIDE_EFFECT_LEVELS
            .iter()
            .copied()
            .filter(|level| !ask.contains(level))
            .collect();
        assert_eq!(
            dropped,
            vec!["workspace_write"],
            "auto-edit may stop asking about workspace writes and nothing else"
        );
        assert!(
            !ask.is_empty(),
            "an empty ask set would auto-approve the whole mutating ladder"
        );
        for level in &ask {
            assert!(
                MUTATING_SIDE_EFFECT_LEVELS.contains(level),
                "{level} is not on Harn's mutating ladder"
            );
        }
    }

    /// The default has one owner. If a surface reintroduced its own literal
    /// this would still pass, so it is paired with the surface-level defaults
    /// reading the constant (`App::new`) and the shared fixture column.
    #[test]
    fn the_interactive_default_is_auto_edit_and_headless_is_not() {
        assert_eq!(DEFAULT_INTERACTIVE_APPROVAL_MODE, ApprovalMode::AutoEdit);
        assert_eq!(DEFAULT_HEADLESS_APPROVAL_RUNG, "auto");
        assert_ne!(
            DEFAULT_INTERACTIVE_APPROVAL_MODE.as_str(),
            DEFAULT_HEADLESS_APPROVAL_RUNG,
            "headless has nobody to answer an ask; its default is a separate answer"
        );
    }

    #[test]
    fn auto_edit_mode_asks_for_commands_and_network_but_not_workspace_writes() {
        let doc = mode_policy(ApprovalMode::AutoEdit);
        assert_eq!(
            doc.rules
                .iter()
                .map(|rule| rule.id.as_str())
                .collect::<Vec<_>>(),
            vec![
                "mode-auto-edit-workspace-edits",
                "mode-auto-edit-undeclared-side-effect",
                "mode-auto-edit-side-effects",
                "mode-auto-edit-tools",
            ]
        );
        let by_id = |id: &str| {
            doc.rules
                .iter()
                .find(|rule| rule.id == id)
                .unwrap_or_else(|| panic!("{id} missing"))
        };
        assert!(
            doc.rules
                .iter()
                .filter(|rule| rule.id != "mode-auto-edit-workspace-edits")
                .all(|rule| rule.action == Action::Ask),
            "every rule but the safe-set allow is an ask"
        );
        assert_eq!(
            by_id("mode-auto-edit-side-effects").r#match.get("side_effect"),
            Some(&MatchValue::Many(vec![
                "process_exec".to_string(),
                "network_read".to_string(),
                "network".to_string(),
                "desktop_control".to_string(),
            ]))
        );
        assert_eq!(
            by_id("mode-auto-edit-tools").r#match.get("tool"),
            Some(&MatchValue::Many(vec![
                "delete*".to_string(),
                "move".to_string(),
                "run".to_string(),
                "web_*".to_string(),
            ]))
        );
        // The tier's one `allow` names the safe set by declared side effect, so
        // that nothing it lets through reaches Harn's `default_allow`. It is
        // exactly one rule, and it is keyed on the level and NOT on a tool
        // name — a name matcher would reopen the residue it exists to close.
        let allow: Vec<&Rule> = doc
            .rules
            .iter()
            .filter(|rule| rule.action == Action::Allow)
            .collect();
        assert_eq!(allow.len(), 1, "the mode layer carries exactly one allow");
        assert_eq!(
            allow[0].r#match.get("side_effect"),
            Some(&MatchValue::Many(vec![
                "read_only".to_string(),
                "workspace_write".to_string(),
            ]))
        );
        assert_eq!(
            allow[0].r#match.get("tool"),
            None,
            "keying the allow on a tool name would leave unnamed safe tools on default_allow"
        );
        // It survives into an untrusted workspace's merge, which is safe only
        // because deny outranks allow there. That is pinned separately by
        // `an_untrusted_workspace_still_denies_writes_under_the_new_default`.
    }

    /// The guarantee the flip must not weaken: a folder the user has not
    /// trusted stays read-only, and the new default does not change that.
    #[test]
    fn an_untrusted_workspace_still_denies_writes_under_the_new_default() {
        let doc = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Untrusted,
            WildcardRuleLevel::default(),
        );
        let deny = doc
            .rules
            .iter()
            .find(|rule| rule.id == "workspace-untrusted-read-only")
            .expect("the untrusted overlay must survive the new default");
        assert_eq!(deny.action, Action::Deny);
        assert_eq!(
            deny.r#match.get("side_effect"),
            Some(&mutating_side_effect_levels()),
            "workspace_write must still be denied outright when the folder is untrusted"
        );
        assert_eq!(doc.allow_sensitive_paths, Some(false));
    }

    #[test]
    fn prompt_mode_asks_for_every_tool() {
        let doc = mode_policy(ApprovalMode::Prompt);
        assert_eq!(doc.rules.len(), 1);
        let rule = &doc.rules[0];
        assert_eq!(rule.id, "mode-prompt-all");
        assert_eq!(rule.action, Action::Ask);
        assert_eq!(
            rule.r#match.get("tool"),
            Some(&MatchValue::One("*".to_string()))
        );
        assert_eq!(rule.source.as_deref(), Some("burin-approval-mode"));
    }

    #[test]
    fn prompt_writes_mode_has_side_effect_and_tool_fallback_rules() {
        let doc = mode_policy(ApprovalMode::PromptWrites);
        assert_eq!(
            doc.rules
                .iter()
                .map(|rule| rule.id.as_str())
                .collect::<Vec<_>>(),
            vec!["mode-prompt-write-side-effects", "mode-prompt-write-tools"]
        );
        assert_eq!(
            doc.rules[0].r#match.get("side_effect"),
            Some(&mutating_side_effect_levels())
        );
        assert_eq!(
            doc.rules[1].r#match.get("tool"),
            Some(&MatchValue::Many(vec![
                "edit".to_string(),
                "write*".to_string(),
                "patch*".to_string(),
                "delete*".to_string(),
                "move".to_string(),
                "run".to_string(),
                "web_*".to_string(),
            ]))
        );
    }

    #[test]
    fn untrusted_workspace_overlay_denies_every_mutating_side_effect() {
        let doc = untrusted_workspace_policy(TrustLevel::Untrusted);
        assert_eq!(doc.rules.len(), 1);
        let rule = &doc.rules[0];
        assert_eq!(rule.id, "workspace-untrusted-read-only");
        assert_eq!(rule.action, Action::Deny);
        assert_eq!(
            rule.r#match.get("side_effect"),
            Some(&mutating_side_effect_levels())
        );

        assert!(untrusted_workspace_policy(TrustLevel::Trusted)
            .rules
            .is_empty());
    }

    #[test]
    fn trusted_workspace_policy_removes_privilege_granting_surface() {
        let doc = PolicyDocument {
            rules: vec![
                rule("allow-edit", Action::Allow, "tool", "edit"),
                rule("ask-run", Action::Ask, "tool", "run"),
                rule("deny-env", Action::Deny, "path", "**/.env*"),
            ],
            auto_approve: Some(vec!["read".to_string()]),
            write_path_allowlist: Some(vec!["src/**".to_string()]),
            external_roots: Some(vec!["/tmp".to_string()]),
            allow_external_paths: Some(true),
            allow_sensitive_paths: Some(true),
            repeat_limit: Some(2),
            repeat_action: Some(Action::Allow),
            ..Default::default()
        };

        let trusted = trusted_workspace_policy(doc);

        assert_eq!(
            trusted
                .rules
                .iter()
                .map(|rule| rule.id.as_str())
                .collect::<Vec<_>>(),
            vec!["ask-run", "deny-env"]
        );
        assert_eq!(trusted.auto_approve, None);
        assert_eq!(trusted.write_path_allowlist, None);
        assert_eq!(trusted.external_roots, None);
        assert_eq!(trusted.allow_external_paths, None);
        assert_eq!(trusted.allow_sensitive_paths, None);
        assert_eq!(trusted.repeat_limit, None);
        assert_eq!(trusted.repeat_action, None);
    }

    #[test]
    fn merge_policies_preserves_layer_order_and_dedupes_lists() {
        let left = PolicyDocument {
            rules: vec![rule("base", Action::Deny, "path", "**/.env*")],
            auto_approve: Some(vec!["read".to_string(), "status".to_string()]),
            allow_sensitive_paths: Some(false),
            repeat_limit: Some(1),
            repeat_action: Some(Action::Ask),
            ..Default::default()
        };
        let right = PolicyDocument {
            rules: vec![rule("user", Action::Allow, "tool", "read")],
            auto_approve: Some(vec!["status".to_string(), "diff".to_string()]),
            allow_sensitive_paths: Some(true),
            repeat_limit: Some(5),
            repeat_action: Some(Action::Deny),
            ..Default::default()
        };

        let merged = merge_policies(&[left, right]);

        assert_eq!(
            merged
                .rules
                .iter()
                .map(|rule| rule.id.as_str())
                .collect::<Vec<_>>(),
            vec!["base", "user"]
        );
        assert_eq!(
            merged.auto_approve,
            Some(vec![
                "read".to_string(),
                "status".to_string(),
                "diff".to_string()
            ])
        );
        assert_eq!(merged.allow_sensitive_paths, Some(true));
        assert_eq!(merged.repeat_limit, Some(5));
        assert_eq!(merged.repeat_action, Some(Action::Deny));
    }

    #[test]
    fn normalization_drops_negative_repeat_thresholds() {
        let document = normalize_document(&json!({
            "repeat_limit": -1,
            "rules": [{
                "id": "negative-repeat",
                "action": "deny",
                "match": {"repeat_count_gte": -2}
            }]
        }));

        assert_eq!(document.repeat_limit, None);
        assert!(document.rules[0].r#match.is_empty());
    }
}

// ---- normalization ----------------------------------------------------------

fn non_empty_string(value: Option<&Value>) -> Option<String> {
    value
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn number_value(value: Option<&Value>) -> Option<i64> {
    value
        .and_then(|value| {
            value.as_i64().or_else(|| {
                value
                    .as_f64()
                    .filter(|number| number.is_finite())
                    .map(|number| number as i64)
            })
        })
        .filter(|value| *value >= 0)
}

fn string_array(value: Option<&Value>) -> Option<Vec<String>> {
    let strings = value?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .map(str::to_string)
        .collect::<Vec<_>>();
    (!strings.is_empty()).then_some(strings)
}

fn string_or_string_array(value: Option<&Value>) -> Option<MatchValue> {
    match value {
        Some(Value::String(value)) if !value.is_empty() => Some(MatchValue::One(value.clone())),
        other => string_array(other).map(MatchValue::Many),
    }
}

fn normalize_document(value: &Value) -> PolicyDocument {
    let object = value.as_object().cloned().unwrap_or_default();
    let rules = object
        .get("rules")
        .and_then(Value::as_array)
        .map(|items| items.iter().map(normalize_rule).collect())
        .unwrap_or_default();
    PolicyDocument {
        managed: object.get("managed").and_then(Value::as_bool),
        locked: object.get("locked").and_then(Value::as_bool),
        rules,
        auto_approve: string_array(object.get("auto_approve")),
        auto_deny: string_array(object.get("auto_deny")),
        require_approval: string_array(object.get("require_approval")),
        write_path_allowlist: string_array(object.get("write_path_allowlist")),
        external_roots: string_array(object.get("external_roots")),
        allow_external_paths: object.get("allow_external_paths").and_then(Value::as_bool),
        allow_sensitive_paths: object.get("allow_sensitive_paths").and_then(Value::as_bool),
        repeat_limit: number_value(object.get("repeat_limit")),
        repeat_action: object
            .get("repeat_action")
            .and_then(Value::as_str)
            .and_then(Action::parse),
    }
}

/// Parse one persisted policy object without laundering malformed fields into
/// defaults. Missing optional fields are still normalized by
/// [`normalize_document`]; a present field with the wrong shape is an error.
pub fn parse_persisted_policy(value: &Value) -> std::result::Result<PolicyDocument, String> {
    let object = value
        .as_object()
        .ok_or_else(|| "top-level JSON value must be an object".to_string())?;
    const DOCUMENT_KEYS: &[&str] = &[
        "version", "managed", "locked", "rules", "auto_approve", "auto_deny",
        "require_approval", "write_path_allowlist", "external_roots",
        "allow_external_paths", "allow_sensitive_paths", "repeat_limit", "repeat_action",
    ];
    if let Some(key) = object.keys().find(|key| !DOCUMENT_KEYS.contains(&key.as_str())) {
        return Err(format!("document contains unknown field {key}"));
    }
    if let Some(version) = object.get("version") {
        if version.as_i64() != Some(1) {
            return Err("version must be the integer 1".to_string());
        }
    }
    for key in ["managed", "locked", "allow_external_paths", "allow_sensitive_paths"] {
        if object.get(key).is_some_and(|value| !value.is_boolean()) {
            return Err(format!("{key} must be a boolean"));
        }
    }
    for key in [
        "auto_approve",
        "auto_deny",
        "require_approval",
        "write_path_allowlist",
        "external_roots",
    ] {
        if let Some(value) = object.get(key) {
            let Some(values) = value.as_array() else {
                return Err(format!("{key} must be an array of strings"));
            };
            if values.iter().any(|value| !value.is_string()) {
                return Err(format!("{key} must contain only strings"));
            }
        }
    }
    if let Some(value) = object.get("repeat_limit") {
        if value.as_i64().is_none_or(|number| number < 0) {
            return Err("repeat_limit must be a non-negative integer".to_string());
        }
    }
    if let Some(value) = object.get("repeat_action") {
        if value.as_str().and_then(Action::parse).is_none() {
            return Err("repeat_action must be allow, ask, or deny".to_string());
        }
    }
    if let Some(value) = object.get("rules") {
        let Some(rules) = value.as_array() else {
            return Err("rules must be an array".to_string());
        };
        for (index, rule) in rules.iter().enumerate() {
            validate_persisted_rule(rule).map_err(|error| format!("rules[{index}].{error}"))?;
        }
    }
    Ok(normalize_document(value))
}

fn validate_persisted_rule(value: &Value) -> std::result::Result<(), String> {
    let object = value
        .as_object()
        .ok_or_else(|| "rule must be an object".to_string())?;
    const RULE_KEYS: &[&str] = &[
        "id", "action", "match", "allow", "ask", "deny", "reason", "source", "created_at",
        "approval_memory_family",
    ];
    if let Some(key) = object.keys().find(|key| !RULE_KEYS.contains(&key.as_str())) {
        return Err(format!("rule contains unknown field {key}"));
    }
    let explicit_action = object.get("action");
    let shorthand = ["allow", "ask", "deny"]
        .into_iter()
        .filter(|key| object.contains_key(*key))
        .collect::<Vec<_>>();
    let (_action, match_value) = match explicit_action {
        Some(value) => {
            if !shorthand.is_empty() {
                return Err("action/match form cannot include allow, ask, or deny shorthand".to_string());
            }
            let action = value
                .as_str()
                .and_then(Action::parse)
                .ok_or_else(|| "action must be allow, ask, or deny".to_string())?;
            let match_value = object.get("match").ok_or_else(|| "match is required".to_string())?;
            (action, match_value)
        }
        None => {
            if object.contains_key("match") {
                return Err("match requires an explicit action".to_string());
            }
            if shorthand.len() != 1 {
                return Err("exactly one of allow, ask, or deny is required".to_string());
            }
            let action = Action::parse(shorthand[0]).expect("known shorthand");
            (action, &object[shorthand[0]])
        }
    };
    if let Some(id) = object.get("id") {
        if id.as_str().is_none_or(str::is_empty) {
            return Err("id must be a non-empty string".to_string());
        }
    }
    for key in ["reason", "source", "created_at"] {
        if object.get(key).is_some_and(|value| !value.is_string()) {
            return Err(format!("{key} must be a string"));
        }
    }
    if let Some(family) = object.get("approval_memory_family") {
        let valid = family.as_str().is_some_and(|text| {
            text.len() == 71
                && text.starts_with("sha256:")
                && text[7..].bytes().all(|byte| byte.is_ascii_hexdigit())
        });
        if !valid
            || object.get("source").and_then(Value::as_str) != Some("burin-approval-memory")
            || object.get("action").and_then(Value::as_str) != Some("allow")
        {
            return Err("approval_memory_family requires an in-flow approval and a sha256 identity".to_string());
        }
    }
    let fields = match_value
        .as_object()
        .ok_or_else(|| "match must be an object".to_string())?;
    for (key, value) in fields {
        if key == "repeat_count_gte" {
            if value.as_i64().is_none_or(|number| number < 0) {
                return Err("match.repeat_count_gte must be a non-negative integer".to_string());
            }
            continue;
        }
        if !MATCH_KEYS.contains(&key.as_str()) {
            return Err(format!("match contains unknown field {key}"));
        }
        let valid = value.as_str().is_some_and(|value| !value.is_empty())
            || value.as_array().is_some_and(|values| {
                !values.is_empty()
                    && values
                        .iter()
                        .all(|value| value.as_str().is_some_and(|value| !value.is_empty()))
            });
        if !valid {
            return Err(format!("match.{key} must be a string or non-empty array of strings"));
        }
    }
    if object.contains_key("approval_memory_family") {
        if fields.len() != 2 || !fields.contains_key("tool") || !fields.contains_key("path") {
            return Err("portable approval memory requires only tool and path matchers".to_string());
        }
        let paths = fields["path"]
            .as_array()
            .map_or_else(|| vec![&fields["path"]], |values| values.iter().collect());
        for path in paths {
            let Some(path) = path.as_str() else {
                return Err("portable approval memory path must be a string".to_string());
            };
            let relative = std::path::Path::new(path);
            if path.is_empty()
                || path.starts_with('\\')
                || relative.is_absolute()
                || relative.components().any(|part| {
                    matches!(part, std::path::Component::ParentDir | std::path::Component::CurDir)
                })
            {
                return Err("portable approval memory path must stay root-relative".to_string());
            }
        }
    }
    Ok(())
}

/// Normalize an in-memory policy assembled by a trusted caller.
///
/// Persisted files must enter through [`parse_persisted_policy`], which rejects
/// malformed fields before normalization. Harn-linked adapters use this helper
/// only for constructed engine inputs.
pub fn policy_document_from_json(value: &Value) -> PolicyDocument {
    normalize_document(value)
}

fn normalize_rule(value: &Value) -> Rule {
    let object = value.as_object().cloned().unwrap_or_default();
    let action = object
        .get("action")
        .and_then(Value::as_str)
        .and_then(Action::parse)
        .or_else(|| shorthand_action(&object))
        .unwrap_or(Action::Ask);
    let match_source = object
        .get("match")
        .filter(|v| v.is_object())
        .cloned()
        .or_else(|| {
            object
                .get(action.as_str())
                .filter(|v| v.is_object())
                .cloned()
        })
        .unwrap_or_else(|| Value::Object(Map::new()));
    let r#match = normalize_rule_match_value(&match_source);
    let id = object
        .get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| stable_rule_id(action, &r#match));
    Rule {
        id,
        action,
        r#match,
        reason: non_empty_string(object.get("reason")),
        source: non_empty_string(object.get("source")),
        created_at: non_empty_string(object.get("created_at")),
        approval_memory_family: non_empty_string(object.get("approval_memory_family")),
    }
}

fn normalize_rule_match_value(value: &Value) -> RuleMatch {
    let object = value.as_object().cloned().unwrap_or_default();
    let mut r#match = RuleMatch::default();
    for key in MATCH_KEYS {
        if let Some(patterns) = string_or_string_array(object.get(*key)) {
            r#match.set(key, patterns);
        }
    }
    if let Some(number) = number_value(object.get("repeat_count_gte")) {
        r#match.set_repeat(number);
    }
    r#match
}

fn shorthand_action(object: &Map<String, Value>) -> Option<Action> {
    if object.contains_key("allow") {
        Some(Action::Allow)
    } else if object.contains_key("ask") {
        Some(Action::Ask)
    } else if object.contains_key("deny") {
        Some(Action::Deny)
    } else {
        None
    }
}

#[cfg(test)]
mod untrusted_workspace_ask_tests {
    use super::*;

    fn borrowed_id_rule(action: Action, source: Option<&str>) -> Rule {
        let mut rule_match = RuleMatch::default();
        rule_match.set("side_effect", mutating_side_effect_levels());
        Rule {
            id: UNTRUSTED_WORKSPACE_RULE_ID.to_string(),
            action,
            r#match: rule_match,
            reason: None,
            source: source.map(str::to_string),
            created_at: None,
            approval_memory_family: None,
        }
    }

    /// The positive control: the overlay's own refusal is the thing that
    /// becomes a question. Without this, the negative control below would
    /// pass on a rewrite that changed nothing at all.
    #[test]
    fn the_trust_overlays_own_refusal_becomes_a_question() {
        let mut document = untrusted_workspace_policy(TrustLevel::Untrusted);
        assert_eq!(document.rules[0].action, Action::Deny);
        raise_untrusted_workspace_to_ask(&mut document);
        assert_eq!(document.rules[0].action, Action::Ask);
    }

    /// Rule ids in the user layer are author-controlled. A user rule that
    /// borrows the builtin id is the user's own refusal, and softening it into
    /// a question would weaken a policy this feature never asked about.
    #[test]
    fn a_user_rule_borrowing_the_builtin_id_keeps_its_refusal() {
        let mut document = PolicyDocument {
            rules: vec![
                borrowed_id_rule(Action::Deny, None),
                borrowed_id_rule(Action::Deny, Some("hand-written")),
            ],
            ..Default::default()
        };
        raise_untrusted_workspace_to_ask(&mut document);
        assert!(
            document
                .rules
                .iter()
                .all(|rule| rule.action == Action::Deny),
            "only the rule the trust overlay wrote may be raised: {:?}",
            document.rules.iter().map(|r| r.action).collect::<Vec<_>>()
        );
    }
}
