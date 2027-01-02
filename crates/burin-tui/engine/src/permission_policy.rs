//! Projection from Burin-owned policy persistence into Harn's evaluator.

use burin_tui_permissions::permission_policy::{
    Action, ApprovalMode, Evaluation, PolicyDocument, PolicyRequest, Rule, TrustLevel,
    WorkspaceBoundary,
};
use burin_tui_util::protected_paths::ProtectedPaths;
use harn_serve::{
    PolicyAction as HarnAction, PolicyRule as HarnRule, ToolApprovalPolicy, ToolApprovalRequest,
};
use serde_json::{Map, Value};

/// Evaluate a persisted Burin policy through Harn's canonical approval
/// engine. The returned receipt proves which semantic path fired.
pub fn evaluate_permission_policy(policy: &PolicyDocument, request: &PolicyRequest) -> Evaluation {
    let harn_policy = project_policy(policy);
    let harn_request = project_request(request);
    let decision = harn_policy.evaluate_request(&harn_request);
    let rule = decision
        .matched_rule
        .as_ref()
        .filter(|matched| ["rules", "user", "mode"].contains(&matched.source.as_str()))
        .and_then(|matched| {
            matched
                .index
                .and_then(|index| policy.rules.get(index))
                .or_else(|| {
                    matched
                        .id
                        .as_ref()
                        .and_then(|id| policy.rules.iter().find(|rule| &rule.id == id))
                })
        })
        .cloned();
    Evaluation {
        action: action_from_harn(&decision.action),
        rule,
        reason: decision.reason,
        receipt: decision.receipt,
    }
}

/// The files whose text Burin may not put into a prompt by itself, as if each
/// were opened with `look`. The host's side of `lib/host/file-access.harn`: a
/// rule that asks about one file holds it back, a setting that asks about every
/// read doesn't.
#[must_use]
pub fn protected_paths(project_root: &str, explicit_trust: Option<TrustLevel>) -> ProtectedPaths {
    let policy = burin_tui_permissions::build_effective_policy_without_path_approval_memory(
        project_root,
        ApprovalMode::Auto,
        explicit_trust,
    );
    let root = std::path::PathBuf::from(project_root);
    let action = move |path: Option<&str>| {
        let request = PolicyRequest {
            tool_name: "look".to_string(),
            args: path
                .map(|path| ("file".to_string(), Value::from(path)))
                .into_iter()
                .collect(),
            policy_decision: Some(Map::from_iter([(
                "context".to_string(),
                serde_json::json!({"side_effect": "read_only"}),
            )])),
            approval_request: None,
            workspace_boundary: Some(WorkspaceBoundary {
                root: root.clone(),
                declared_paths: path.map(str::to_string).into_iter().collect(),
            }),
        };
        evaluate_permission_policy(&policy, &request).action
    };
    let asks_for_every_read = action(None) == Action::Ask;
    ProtectedPaths::new(move |path| match action(Some(path)) {
        Action::Allow => false,
        Action::Ask => !asks_for_every_read,
        Action::Deny => true,
    })
}

fn project_request(request: &PolicyRequest) -> ToolApprovalRequest {
    serde_json::from_value(serde_json::json!({
        "tool_name": request.tool_name,
        "arguments": request.args,
        "policy_decision": project_policy_decision(request),
        "approval_request": request.approval_request,
        "workspace_boundary": request.workspace_boundary.as_ref().map(|boundary| {
            serde_json::json!({"root": boundary.root})
        }),
    }))
    .expect("Burin must project a valid Harn approval request")
}

/// Project raw native-tool arguments onto Harn's host-request context.
///
/// Harn owns normalization and matcher semantics. Burin only supplies the
/// native request shape through the evaluator's documented `rawInput` seam so
/// generic host tools receive the same path/command/URL candidates as VM tools.
fn project_policy_decision(request: &PolicyRequest) -> Option<Value> {
    let mut decision = request.policy_decision.clone().unwrap_or_default();
    normalize_undeclared_side_effect(&mut decision);
    if !request.args.is_empty() {
        let context = decision
            .entry("context".to_string())
            .or_insert_with(|| Value::Object(Map::new()));
        if let Value::Object(context) = context {
            let raw_input = context
                .entry("rawInput".to_string())
                .or_insert_with(|| Value::Object(Map::new()));
            if let Value::Object(raw_input) = raw_input {
                for (key, value) in &request.args {
                    raw_input
                        .entry(key.clone())
                        .or_insert_with(|| value.clone());
                }
            }
        }
    }
    if let Some(boundary) = request.workspace_boundary.as_ref() {
        project_workspace_boundary(&mut decision, boundary);
    }
    (!decision.is_empty()).then(|| Value::Object(decision))
}

/// Hand the evaluator the classified path entries a live call would carry.
///
/// Inside a run, Harn derives these from the tool's annotated path parameters
/// and the execution root. Outside a run there are no annotations and no
/// execution root, so the request states which values are paths and where the
/// workspace is, and Harn's own `classify_workspace_path` does the rest. The
/// entries travel on the host-context `paths` seam Harn already reads, so the
/// external-path default guard fires with the same source and reason a live
/// denial reports (bc#7555). Burin never decides "outside" itself.
fn project_workspace_boundary(
    decision: &mut Map<String, Value>,
    boundary: &burin_tui_permissions::permission_policy::WorkspaceBoundary,
) {
    let entries = boundary
        .declared_paths
        .iter()
        .map(|path| harn_vm::workspace_path::classify_workspace_path(path, Some(&boundary.root)))
        .map(|entry| serde_json::to_value(entry).expect("Harn path entries serialize"))
        .collect::<Vec<_>>();
    if entries.is_empty() {
        return;
    }
    let context = decision
        .entry("context".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    let Value::Object(context) = context else {
        return;
    };
    match context
        .entry("paths".to_string())
        .or_insert_with(|| Value::Array(Vec::new()))
    {
        Value::Array(paths) => paths.extend(entries),
        other => *other = Value::Array(entries),
    }
}

/// Give a request with no declared side effect the explicit level that means
/// "none was declared", so a rule can match on it.
///
/// Harn reports `context.side_effect` as `null` when the tool has no entry in
/// `tool_annotations` at all — every MCP tool, and any tool a script mounted at
/// runtime. A rule's `side_effect` matcher is skipped when the RULE's list is
/// empty, but when it is non-empty it needs a value from the REQUEST to glob
/// against; an absent one matches nothing, so every mutating rule silently
/// failed to fire and the evaluator fell through to its allow default.
///
/// Absence and "none" are the same fact, and only one of them is expressible in
/// a policy document. Normalizing here — at the seam that owns the request shape
/// on the way into Harn's evaluator — means the policy layer can state the rule
/// once instead of every mode remembering that absence exists.
///
/// This only ever narrows: it turns a call nothing matched into one an `ask` or
/// `deny` rule can match.
fn normalize_undeclared_side_effect(decision: &mut Map<String, Value>) {
    let context = decision
        .entry("context".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    let Value::Object(context) = context else {
        return;
    };
    let declared = ["side_effect", "sideEffect", "requested_side_effect_level"]
        .iter()
        .any(|key| context.get(*key).is_some_and(|value| !value.is_null()));
    if !declared {
        context.insert(
            "side_effect".to_string(),
            Value::String(
                burin_tui_permissions::permission_policy::UNDECLARED_SIDE_EFFECT_LEVEL.to_string(),
            ),
        );
    }
}

fn project_policy(policy: &PolicyDocument) -> ToolApprovalPolicy {
    // Every Burin external root is a read root (Burin generates its read-only
    // rule), which is what a bare path means to Harn. The conversion is the
    // identity until the Harn pin types these roots.
    #[allow(clippy::useless_conversion)]
    let external_roots = policy
        .external_roots
        .clone()
        .unwrap_or_default()
        .into_iter()
        .map(Into::into)
        .collect();
    ToolApprovalPolicy {
        rules: policy.rules.iter().map(project_rule).collect(),
        auto_approve: policy.auto_approve.clone().unwrap_or_default(),
        auto_deny: policy.auto_deny.clone().unwrap_or_default(),
        require_approval: policy.require_approval.clone().unwrap_or_default(),
        write_path_allowlist: policy.write_path_allowlist.clone().unwrap_or_default(),
        allow_sensitive_paths: policy.allow_sensitive_paths.unwrap_or(false),
        sensitive_path_patterns: Vec::new(),
        allow_external_paths: policy.allow_external_paths.unwrap_or(false),
        external_roots,
        repeat_limit: policy
            .repeat_limit
            .and_then(|limit| u64::try_from(limit).ok()),
        repeat_action: policy.repeat_action.map(action_to_harn),
    }
}

fn project_rule(rule: &Rule) -> HarnRule {
    serde_json::from_value(rule.to_harn_wire_json())
        .expect("Burin policy normalization must produce a valid Harn rule")
}

fn action_to_harn(action: Action) -> HarnAction {
    match action {
        Action::Allow => HarnAction::Allow,
        Action::Ask => HarnAction::Ask,
        Action::Deny => HarnAction::Deny,
    }
}

fn action_from_harn(action: &str) -> Action {
    match action {
        "deny" => Action::Deny,
        "ask" => Action::Ask,
        "allow" => Action::Allow,
        other => panic!("Harn returned unsupported policy action `{other}`"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_permissions::permission_policy::{
        effective_data_only_policy_from_layers, effective_policy_from_layers,
        parse_persisted_policy, policy_document_from_json, ApprovalMode, Layer,
        PolicyLoadDiagnostic, PolicyLoadResult, TrustLevel, WorkspaceBoundary,
    };
    use burin_tui_util::permissions_config::WildcardRuleLevel;
    use harn_serve::PolicyRuleMatch as HarnRuleMatch;
    use serde_json::json;

    fn string_field<'a>(value: &'a Value, key: &str) -> &'a str {
        value[key]
            .as_str()
            .unwrap_or_else(|| panic!("missing string field `{key}`"))
    }

    fn policy(rules: Value) -> PolicyDocument {
        policy_document_from_json(&json!({
            "allow_sensitive_paths": true,
            "rules": rules
        }))
    }

    fn request(tool_name: &str) -> PolicyRequest {
        PolicyRequest {
            tool_name: tool_name.to_string(),
            workspace_boundary: Some(test_workspace_boundary()),
            ..Default::default()
        }
    }

    fn test_workspace_boundary() -> WorkspaceBoundary {
        WorkspaceBoundary {
            root: std::env::current_dir().expect("test workspace exists"),
            declared_paths: Vec::new(),
        }
    }

    #[test]
    fn harn_evaluator_fires_and_preserves_deny_ask_allow_precedence() {
        let policy = policy(json!([
            { "id": "allow", "action": "allow", "match": { "tool": "run" } },
            { "id": "ask", "action": "ask", "match": { "tool": "run" } },
            { "id": "deny", "action": "deny", "match": { "tool": "run" } },
        ]));
        let evaluation = evaluate_permission_policy(&policy, &request("run"));
        assert_eq!(evaluation.action, Action::Deny);
        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("deny")
        );
        assert_eq!(
            evaluation.receipt["type"],
            "harn.permission_policy_decision.v1"
        );
    }

    #[test]
    fn burin_and_harn_matcher_registries_stay_in_lockstep() {
        assert_eq!(
            burin_tui_permissions::permission_policy::RuleMatch::recognized_keys(),
            HarnRuleMatch::KEYS
        );
    }

    /// bc#7536. The projection a surface validates `--side-effect` against has
    /// to be the ladder itself, in rank order, or the validator refuses a real
    /// level or admits an invented one.
    #[test]
    fn burin_side_effect_ladder_tracks_harns_typed_ladder() {
        use harn_vm::tool_annotations::SideEffectLevel;

        let expected = SideEffectLevel::ALL
            .iter()
            .map(SideEffectLevel::as_str)
            .collect::<Vec<_>>();

        assert_eq!(
            burin_tui_permissions::permission_policy::SIDE_EFFECT_LEVELS,
            expected
        );
        assert!(burin_tui_permissions::permission_policy::is_side_effect_level("workspace_write"));
        assert!(!burin_tui_permissions::permission_policy::is_side_effect_level("file_write"));
    }

    #[test]
    fn burin_mutating_policy_tracks_harns_typed_side_effect_ladder() {
        use harn_vm::tool_annotations::SideEffectLevel;

        let expected = SideEffectLevel::ALL
            .iter()
            .filter(|level| level.rank() >= SideEffectLevel::WorkspaceWrite.rank())
            .map(SideEffectLevel::as_str)
            .collect::<Vec<_>>();

        assert_eq!(
            burin_tui_permissions::permission_policy::MUTATING_SIDE_EFFECT_LEVELS,
            expected
        );
    }

    #[test]
    fn no_matching_rule_returns_harn_default_with_no_fabricated_rule() {
        let policy = policy(json!([
            { "id": "write", "action": "ask", "match": { "tool": "write" } },
        ]));
        let evaluation = evaluate_permission_policy(&policy, &request("run"));
        assert_eq!(evaluation.action, Action::Allow);
        assert!(evaluation.rule.is_none());
        assert_eq!(evaluation.receipt["matched_rule"], Value::Null);
    }

    #[test]
    fn matched_rule_index_disambiguates_duplicate_persisted_ids() {
        let policy = policy(json!([
            { "id": "duplicate", "action": "allow", "match": { "tool": "run" } },
            { "id": "duplicate", "action": "deny", "match": { "tool": "run" } },
        ]));

        let evaluation = evaluate_permission_policy(&policy, &request("run"));

        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.action),
            Some(Action::Deny)
        );
        assert_eq!(evaluation.receipt["matched_rule"]["index"], 1);
    }

    #[test]
    fn explicit_and_generated_reasons_round_trip_from_harn() {
        let explicit = policy(json!([
            {
                "id": "deny",
                "action": "deny",
                "match": { "tool": "run" },
                "reason": "destructive command"
            },
        ]));
        assert_eq!(
            evaluate_permission_policy(&explicit, &request("run")).reason,
            "destructive command"
        );
        let generated = policy(json!([
            { "id": "ask", "action": "ask", "match": { "tool": "run" } },
        ]));
        assert_eq!(
            evaluate_permission_policy(&generated, &request("run")).reason,
            "tool 'run' matched policy rule"
        );
    }

    #[test]
    fn generic_host_arguments_reach_harn_matchers() {
        let policy = policy(json!([{
            "id": "read-src",
            "action": "allow",
            "match": { "tool": "read", "path": "src/**" },
            "reason": "trusted source tree"
        }]));
        let request = PolicyRequest {
            tool_name: "read".to_string(),
            args: json!({"path": "src/main.rs"})
                .as_object()
                .expect("object")
                .clone(),
            ..request("read")
        };

        let evaluation = evaluate_permission_policy(&policy, &request);

        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("read-src")
        );
        assert_eq!(evaluation.reason, "trusted source tree");
    }

    #[test]
    fn harn_receives_only_scoped_allows_when_the_breadth_gate_is_strict() {
        let user = parse_persisted_policy(&json!({ "rules": [
            { "id": "empty", "action": "allow", "match": {} },
            { "id": "path-star", "action": "allow", "match": { "path": "*" } },
            { "id": "src", "action": "allow", "match": { "path": "src/**" } }
        ] }))
        .expect("valid authored policy");
        let policy = |level| {
            effective_policy_from_layers(
                &user,
                &PolicyDocument::default(),
                ApprovalMode::Auto,
                TrustLevel::Trusted,
                level,
            )
        };
        let run = request("run");
        let strict = evaluate_permission_policy(&policy(WildcardRuleLevel::Never), &run);
        assert!(strict.rule.is_none(), "Harn must not see the empty allow");
        let permissive = evaluate_permission_policy(&policy(WildcardRuleLevel::Always), &run);
        assert_eq!(
            permissive.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("empty")
        );

        let read_src = PolicyRequest {
            tool_name: "read".to_string(),
            args: json!({"path": "src/main.rs"})
                .as_object()
                .expect("object")
                .clone(),
            ..request("read")
        };
        let scoped = evaluate_permission_policy(&policy(WildcardRuleLevel::Never), &read_src);
        assert_eq!(
            scoped.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("src")
        );
    }

    // ---- cross-surface decision parity (bc#6485) ---------------------------

    /// The shared corpus, also consumed by
    /// `Tests/BurinCoreTests/PermissionPolicyParityTests.swift`. Same path
    /// idiom as the approval-policy vocabulary fixture in the headless crate.
    fn parity_corpus() -> Value {
        let path = std::path::Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Sources/BurinCore/Resources/permission-policy-parity.fixture.json"
        ));
        serde_json::from_str(&std::fs::read_to_string(path).expect("parity corpus"))
            .expect("parity corpus json")
    }

    fn corpus_document(case: &Value, key: &str, layer: Layer) -> PolicyDocument {
        match case.get(key) {
            Some(value) => match parse_persisted_policy(value) {
                Ok(document) => document,
                Err(problem) => PolicyLoadResult::Invalid(PolicyLoadDiagnostic {
                    path: std::path::PathBuf::from(format!("<parity-corpus:{key}>")),
                    problem,
                })
                .for_execution(layer),
            },
            None => PolicyDocument::default(),
        }
    }

    /// One expected decision covers both surfaces, including every approval
    /// mode. Quarantines cannot hide a disagreement.
    #[test]
    fn parity_corpus_has_no_quarantines_and_covers_every_approval_mode() {
        let corpus = parity_corpus();
        assert_eq!(corpus["schemaVersion"].as_i64(), Some(1));
        let cases = corpus["cases"].as_array().expect("cases");
        assert!(!cases.is_empty(), "corpus must not be empty");

        let mut modes = std::collections::BTreeSet::new();
        for case in cases {
            let name = string_field(case, "name");
            assert!(
                case.get("decision").is_some() && case.get("divergence").is_none(),
                "{name}: a shared decision is required; quarantines are forbidden"
            );
            assert!(
                case.get("why").and_then(Value::as_str).is_some(),
                "{name}: every case must say what it covers"
            );
            modes.insert(
                case.get("approvalMode")
                    .and_then(Value::as_str)
                    .unwrap_or("auto"),
            );
        }
        assert_eq!(
            modes,
            std::collections::BTreeSet::from(["auto", "auto-edit", "prompt", "prompt-writes"])
        );
    }

    /// The merged document a case describes, through the real layering seam.
    fn corpus_policy(case: &Value) -> PolicyDocument {
        let trust = match case.get("workspaceTrust").and_then(Value::as_str) {
            Some("untrusted") => TrustLevel::Untrusted,
            _ => TrustLevel::Trusted,
        };
        let mode = ApprovalMode::parse(
            case.get("approvalMode")
                .and_then(Value::as_str)
                .unwrap_or("auto"),
        );
        effective_policy_from_layers(
            &corpus_document(case, "user", Layer::User),
            &corpus_document(case, "workspace", Layer::Workspace),
            mode,
            trust,
            corpus_wildcard_level(case),
        )
    }

    /// The corpus case's wildcard level, defaulting to the shipped one so every
    /// pre-existing case keeps asserting the default posture.
    fn corpus_wildcard_level(case: &Value) -> WildcardRuleLevel {
        match case.get("wildcardRules").and_then(Value::as_str) {
            Some("never") => WildcardRuleLevel::Never,
            Some("always") => WildcardRuleLevel::Always,
            Some("trustedOnly") => WildcardRuleLevel::TrustedOnly,
            Some(other) => panic!("corpus case declares unknown wildcardRules {other:?}"),
            None => WildcardRuleLevel::default(),
        }
    }

    fn corpus_request(case: &Value) -> PolicyRequest {
        let request_spec = &case["request"];
        PolicyRequest {
            tool_name: string_field(request_spec, "tool").to_string(),
            args: request_spec
                .get("args")
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default(),
            policy_decision: request_spec
                .get("policyDecision")
                .and_then(Value::as_object)
                .cloned(),
            approval_request: request_spec
                .get("approvalRequest")
                .and_then(Value::as_object)
                .cloned(),
            workspace_boundary: Some(test_workspace_boundary()),
        }
    }

    /// The single answer both surfaces must produce.
    fn corpus_expected_harn_answer(case: &Value) -> &Value {
        &case["decision"]
    }

    /// The instrument itself: one corpus, evaluated through the real layering
    /// seam and Harn's engine, asserted on action AND matched rule id.
    #[test]
    fn harn_evaluator_matches_the_shared_parity_corpus() {
        for case in parity_corpus()["cases"].as_array().expect("cases") {
            let name = string_field(case, "name");
            let expected = corpus_expected_harn_answer(case);
            let expected_action = string_field(expected, "action");
            assert_ne!(
                expected_action, "no_match",
                "{name}: Harn has no no-match state; it returns its allow default"
            );

            let policy = corpus_policy(case);
            let request = corpus_request(case);

            let evaluation = evaluate_permission_policy(&policy, &request);
            assert_eq!(
                evaluation.action.as_str(),
                expected_action,
                "{name}: action"
            );
            assert_eq!(
                evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
                expected["rule"].as_str(),
                "{name}: matched rule"
            );
        }
    }

    /// The cross-surface half of the instrument (bc#6486): the document the TUI
    /// actually *injects* must produce the same answer as the document it merged.
    ///
    /// Injection is not transport. `to_harn_wire_json` deliberately drops the
    /// persistence-only fields Harn rejects, and dropping the wrong one would
    /// change a decision rather than fail loudly — which is exactly what the
    /// `source` leak nearly did in the other direction. Evaluating the projected
    /// document against the corpus's expected harn-side answer closes that gap
    /// for every case at once.
    #[test]
    fn the_injected_wire_projection_decides_every_corpus_case_the_same_way() {
        let mut projections_dropped_something = false;

        for case in parity_corpus()["cases"].as_array().expect("cases") {
            let name = string_field(case, "name");
            let expected = corpus_expected_harn_answer(case);
            let policy = corpus_policy(case);

            let wire = policy.to_harn_wire_json();
            projections_dropped_something |= wire != policy.to_json();

            let projected =
                ToolApprovalPolicy::from_host_json(wire).expect("valid injected policy");
            let evaluation = projected.evaluate_request(&project_request(&corpus_request(case)));

            assert_eq!(
                evaluation.action.as_str(),
                string_field(expected, "action"),
                "{name}: the injected document decided differently from the merged one"
            );
            assert_eq!(
                evaluation
                    .matched_rule
                    .as_ref()
                    .filter(|rule| ["rules", "user", "mode"].contains(&rule.source.as_str()))
                    .and_then(|rule| rule.id.as_deref()),
                expected["rule"].as_str(),
                "{name}: the injected document matched a different rule"
            );
        }

        // Without this the test could pass by projecting nothing at all, which
        // is the shape a decision-preservation check fails silently in.
        assert!(
            projections_dropped_something,
            "no corpus case exercised the wire projection; it dropped no field \
             anywhere, so agreement proves nothing"
        );
    }

    // ---- the interactive default (auto-edit) -------------------------------

    /// The product claim, decided by the real evaluator on the real merged
    /// document: a fresh session in a trusted workspace with no policy on disk
    /// edits without asking, and still asks before commands and network.
    ///
    /// Falsifier: set `DEFAULT_INTERACTIVE_APPROVAL_MODE` back to
    /// `ApprovalMode::Prompt` and the first loop flips to `ask`.
    #[test]
    fn the_interactive_default_allows_workspace_edits_and_asks_for_commands() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );

        for (tool, side_effect) in [
            ("edit", "workspace_write"),
            ("write", "workspace_write"),
            ("patch", "workspace_write"),
            ("look", "read_only"),
            ("search", "read_only"),
        ] {
            let evaluation =
                evaluate_permission_policy(&policy, &side_effect_request(tool, side_effect));
            assert_eq!(
                evaluation.action,
                Action::Allow,
                "{tool} must run without asking under the interactive default"
            );
        }

        for (tool, side_effect) in [
            ("run", "process_exec"),
            ("web_fetch", "network"),
            ("web_search", "network"),
            ("desktop", "desktop_control"),
            ("delete", "workspace_write"),
            ("move", "workspace_write"),
        ] {
            let evaluation =
                evaluate_permission_policy(&policy, &side_effect_request(tool, side_effect));
            assert_eq!(
                evaluation.action,
                Action::Ask,
                "{tool} must still ask under the interactive default"
            );
        }
    }

    /// The founder repro, decided by the real evaluator: approving
    /// `run make test ... background: true` and then being asked a SECOND time
    /// for `wait_command {handle_id, timeout_ms}` on the handle that `run`
    /// returned (interactive TUI v0.2.1, 2026-09-01).
    ///
    /// The two halves of the fix are owned in different places, so this pins
    /// the half Rust owns. `tools/annotations.harn` declares the handle-scoped
    /// operations `read_only` (asserted by
    /// `test_handle_scoped_commands_declare_no_new_side_effect`); this asserts
    /// that a `read_only` request under BOTH interactive modes resolves to
    /// allow on a tool name no rule mentions — so the level, not the name, is
    /// what decides, and neither `mode-prompt-write-tools` nor
    /// `AUTO_EDIT_ASK_TOOLS` has to grow an entry.
    ///
    /// The `process_exec` control is the point of the test: it is the value
    /// these tools carried before, and it must still ask. A test that only
    /// checked the allow half would pass just as well against a policy that
    /// stopped asking about commands altogether.
    #[test]
    fn a_handle_scoped_command_operation_inherits_the_run_approval() {
        for mode in [ApprovalMode::PromptWrites, ApprovalMode::AutoEdit] {
            let policy = effective_policy_from_layers(
                &PolicyDocument::default(),
                &PolicyDocument::default(),
                mode,
                TrustLevel::Trusted,
                WildcardRuleLevel::default(),
            );

            for tool in ["poll_command", "wait_command", "kill_command"] {
                assert_eq!(
                    evaluate_permission_policy(&policy, &side_effect_request(tool, "read_only"))
                        .action,
                    Action::Allow,
                    "{tool} must not raise a second card under {}",
                    mode.as_str()
                );
                assert_eq!(
                    evaluate_permission_policy(&policy, &side_effect_request(tool, "process_exec"))
                        .action,
                    Action::Ask,
                    "control: {} decided on the level, so process_exec must still ask",
                    mode.as_str()
                );
            }

            // The originating command keeps asking. Without this the pair above
            // is also satisfied by a mode that approves every command.
            assert_eq!(
                evaluate_permission_policy(&policy, &side_effect_request("run", "process_exec"))
                    .action,
                Action::Ask,
                "the run that starts the process must remain the call that asks under {}",
                mode.as_str()
            );
        }
    }

    /// A write to a sensitive path is refused before any rule is consulted, and
    /// the new default does not lift that guard.
    #[test]
    fn the_interactive_default_still_refuses_a_sensitive_path_write() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );
        let request = PolicyRequest {
            tool_name: "edit".to_string(),
            args: json!({"path": ".env"}).as_object().unwrap().clone(),
            ..request("edit")
        };

        let evaluation = evaluate_permission_policy(&policy, &request);

        assert_eq!(evaluation.action, Action::Deny);
        assert_eq!(
            evaluation.receipt["matched_rule"]["source"], "default_sensitive_path",
            "the refusal must come from the sensitive-path guard, not from an unrelated rule"
        );
    }

    /// The untrusted guarantee, at the decision level rather than the document
    /// level: the flip changes nothing for a folder the user has not trusted.
    #[test]
    fn an_untrusted_workspace_still_denies_an_edit_under_the_interactive_default() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Untrusted,
            WildcardRuleLevel::default(),
        );

        let evaluation =
            evaluate_permission_policy(&policy, &side_effect_request("edit", "workspace_write"));

        assert_eq!(evaluation.action, Action::Deny);
        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("workspace-untrusted-read-only")
        );
    }

    /// The residue the tier must close: a tool nothing else names, arriving the
    /// way an MCP tool does — with NO declared side effect at all.
    ///
    /// Harn's evaluator allows what no rule matched, and a `side_effect`
    /// matcher cannot match an absent value, so before this every such tool ran
    /// unasked. The negative control below is the whole point: the same request
    /// under a policy WITHOUT the undeclared rule is allowed, so the green here
    /// is the rule firing and not the request being unreachable.
    #[test]
    fn an_undeclared_tool_asks_under_the_interactive_default() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );
        // No `policy_decision` at all: exactly the shape an MCP tool arrives in.
        let request = PolicyRequest {
            tool_name: "acme_server__place_order".to_string(),
            ..Default::default()
        };

        let evaluation = evaluate_permission_policy(&policy, &request);

        assert_eq!(
            evaluation.action,
            Action::Ask,
            "a tool that declares no side effect must not run unasked"
        );
        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("mode-auto-edit-undeclared-side-effect"),
            "and it must be THIS rule that caught it"
        );

        // Negative control. Drop the one rule and the same request is allowed
        // by Harn's default — proving the assertion above measures the rule,
        // not an unreachable request.
        let mut without = policy.clone();
        without
            .rules
            .retain(|rule| rule.id != "mode-auto-edit-undeclared-side-effect");
        assert_eq!(
            evaluate_permission_policy(&without, &request).action,
            Action::Allow,
            "control: without the rule this is the allow-by-omission hole"
        );
    }

    #[test]
    fn data_only_workspace_denies_network_reads_and_preserves_its_receipt() {
        let policy = effective_data_only_policy_from_layers(
            &PolicyDocument::default(),
            ApprovalMode::Auto,
            WildcardRuleLevel::default(),
        );
        let request = side_effect_request("custom_query", "network_read");
        let denied = evaluate_permission_policy(&policy, &request);
        assert_eq!(denied.action, Action::Deny, "{denied:?}");
        assert_eq!(
            denied.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("workspace-data-only-side-effect")
        );
        let mut without = policy.clone();
        without
            .rules
            .retain(|rule| rule.id != "workspace-data-only-side-effect");
        assert_eq!(
            evaluate_permission_policy(&without, &request).action,
            Action::Allow
        );
        assert_eq!(
            evaluate_permission_policy(
                &policy,
                &side_effect_request("emit_review", "workspace_write")
            )
            .action,
            Action::Allow,
            "the designated review receipt must remain writable"
        );
    }

    /// The allow rule is not decorative: it must be the rule that spoke, so the
    /// receipt names a product decision instead of `default_allow`.
    #[test]
    fn a_workspace_edit_matches_the_named_allow_rule() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );

        let evaluation =
            evaluate_permission_policy(&policy, &side_effect_request("edit", "workspace_write"));

        assert_eq!(evaluation.action, Action::Allow);
        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("mode-auto-edit-workspace-edits")
        );
    }

    /// An `edit` whose side effect is undeclared is NOT the safe case: the
    /// allow rule carries a `side_effect` matcher precisely so a tool that
    /// merely borrows a safe NAME cannot inherit the exemption.
    #[test]
    fn an_edit_with_no_declared_side_effect_still_asks() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );
        let request = PolicyRequest {
            tool_name: "edit".to_string(),
            ..Default::default()
        };

        let evaluation = evaluate_permission_policy(&policy, &request);

        assert_eq!(evaluation.action, Action::Ask);
        assert_eq!(
            evaluation.rule.as_ref().map(|rule| rule.id.as_str()),
            Some("mode-auto-edit-undeclared-side-effect")
        );
    }

    /// The no-match posture, stated over Harn's WHOLE closed ladder rather than
    /// over the levels this tier happens to name: under the interactive
    /// default, a tool carrying any declared level — with a name no rule
    /// mentions — must match a rule, so nothing reaches Harn's `default_allow`.
    ///
    /// A name list cannot satisfy this, which is why the allow rule is keyed on
    /// the level. `SideEffectLevel::ALL` is the enumerator, so a level Harn adds
    /// later fails here instead of silently opening a hole.
    ///
    /// Falsifier: add `tool` back to `mode-auto-edit-workspace-edits`'s match
    /// and `read_only`/`workspace_write` fall through with `rule: None`.
    #[test]
    fn no_declared_side_effect_level_reaches_the_evaluators_default_allow() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );

        for level in harn_vm::tool_annotations::SideEffectLevel::ALL {
            // A name deliberately on no list, so only the level can match.
            let request = side_effect_request("acme_server__frobnicate", level.as_str());
            let evaluation = evaluate_permission_policy(&policy, &request);
            assert!(
                evaluation.rule.is_some(),
                "level {} fell through to default_allow: nothing spoke for it",
                level.as_str()
            );
            let expected = if level == harn_vm::tool_annotations::SideEffectLevel::ReadOnly
                || level == harn_vm::tool_annotations::SideEffectLevel::WorkspaceWrite
            {
                Action::Allow
            } else {
                Action::Ask
            };
            assert_eq!(
                evaluation.action,
                expected,
                "level {} decided the wrong way",
                level.as_str()
            );
        }
    }

    /// The normalization itself, at the seam. `none` must be a value the
    /// mutating ladder does NOT contain, or normalizing would silently promote
    /// every undeclared tool into the untrusted-workspace deny's match set.
    #[test]
    fn the_undeclared_level_is_not_on_the_mutating_ladder() {
        assert!(
            !burin_tui_permissions::permission_policy::MUTATING_SIDE_EFFECT_LEVELS
                .contains(&burin_tui_permissions::permission_policy::UNDECLARED_SIDE_EFFECT_LEVEL),
            "normalizing absence must not change what the mutating rules mean"
        );
        assert_eq!(
            burin_tui_permissions::permission_policy::UNDECLARED_SIDE_EFFECT_LEVEL,
            harn_vm::tool_annotations::SideEffectLevel::default().as_str(),
            "the token must be Harn's own spelling of an undeclared level"
        );
    }

    /// A request carrying the side effect Harn annotates the tool with, which
    /// is what the mode rules match on.
    fn side_effect_request(tool: &str, side_effect: &str) -> PolicyRequest {
        PolicyRequest {
            tool_name: tool.to_string(),
            policy_decision: json!({ "context": { "side_effect": side_effect } })
                .as_object()
                .cloned(),
            ..Default::default()
        }
    }

    /// A rule about one file holds it back, whichever name leads to it. A folder
    /// that isn't trusted keeps its other files readable.
    #[cfg(unix)]
    #[test]
    fn protected_paths_follow_the_rules_and_links_of_a_project() {
        let project = tempfile::tempdir().expect("project");
        let root = project.path();
        for name in ["plan.txt", "open.txt", ".env"] {
            std::fs::write(root.join(name), "text\n").unwrap();
        }
        std::os::unix::fs::symlink("plan.txt", root.join("link.txt")).unwrap();
        std::fs::create_dir(root.join(".burin")).unwrap();
        std::fs::write(
            root.join(".burin/permission-policy.json"),
            r#"{"rules":[{"id":"plan","action":"ask","match":{"path":"**/plan*"}}]}"#,
        )
        .unwrap();
        let home = tempfile::tempdir().expect("home");
        let _env = burin_tui_util::test_env::permission_policy(
            &home.path().join("permission-policy.json"),
            &home.path().join("workspace-trust.json"),
        );
        let held_back = |trust| {
            let protected = super::protected_paths(root.to_str().unwrap(), Some(trust));
            ["plan.txt", "link.txt", ".env", "open.txt"].map(|path| protected.protects(path))
        };
        assert_eq!(held_back(TrustLevel::Trusted), [true, true, true, false]);
        assert_eq!(
            held_back(TrustLevel::Untrusted),
            [false, false, true, false]
        );
    }

    // ---- the workspace boundary outside a run (bc#7555) ---------------------

    /// The issue's exact shape: `look` on a path outside the workspace, under a
    /// policy with no external roots, under `auto`. Live, Harn denies it from
    /// the external-path default guard. `explain` said allow because nothing
    /// told the evaluator where the workspace was.
    ///
    /// Falsifier: the SAME request with `workspace_boundary: None` is allowed,
    /// so the deny below is the boundary firing and not a stricter policy.
    #[test]
    fn a_declared_path_outside_the_workspace_is_denied_by_harns_boundary_guard() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            ApprovalMode::Auto,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );
        let workspace = tempfile::tempdir().expect("workspace");
        let outside = tempfile::tempdir().expect("outside");
        let outside_file = outside.path().join("notes.md");
        let outside_str = outside_file.to_string_lossy().into_owned();

        let request = |boundary: Option<WorkspaceBoundary>| PolicyRequest {
            tool_name: "look".to_string(),
            args: json!({"path": outside_str}).as_object().cloned().unwrap(),
            workspace_boundary: boundary,
            ..Default::default()
        };

        let denied = evaluate_permission_policy(
            &policy,
            &request(Some(WorkspaceBoundary {
                root: workspace.path().to_path_buf(),
                declared_paths: vec![outside_str.clone()],
            })),
        );
        assert_eq!(denied.action, Action::Deny);
        assert_eq!(
            denied.receipt["matched_rule"]["source"], "default_external_path",
            "the refusal must come from Harn's external-path guard: {}",
            denied.receipt
        );
        assert!(
            denied
                .reason
                .ends_with("is outside the workspace and no external root allows it"),
            "reason must be the live denial's wording: {}",
            denied.reason
        );
        assert!(
            denied.rule.is_none(),
            "a default guard fabricates no presentation rule"
        );

        // Harn 159 refuses a path-bearing request without host workspace
        // authority. This control must identify that admission refusal,
        // separately from the measured external-path guard above.
        let control = evaluate_permission_policy(&policy, &request(None));
        assert_eq!(control.action, Action::Deny);
        assert_eq!(
            control.receipt["matched_rule"]["source"],
            "invalid_host_request"
        );
        assert!(control.reason.contains("explicit workspace_boundary"));
    }

    /// The in-workspace control: the boundary must not deny what it should
    /// admit. Relative and absolute spellings of a workspace file both stay
    /// allowed, so the fix cannot pass by denying every declared path.
    #[test]
    fn a_declared_path_inside_the_workspace_stays_allowed() {
        let policy = effective_policy_from_layers(
            &PolicyDocument::default(),
            &PolicyDocument::default(),
            ApprovalMode::Auto,
            TrustLevel::Trusted,
            WildcardRuleLevel::default(),
        );
        let workspace = tempfile::tempdir().expect("workspace");
        let absolute = workspace
            .path()
            .join("src/main.rs")
            .to_string_lossy()
            .into_owned();

        for path in ["src/main.rs".to_string(), absolute] {
            let evaluation = evaluate_permission_policy(
                &policy,
                &PolicyRequest {
                    tool_name: "look".to_string(),
                    args: json!({"path": path}).as_object().cloned().unwrap(),
                    workspace_boundary: Some(WorkspaceBoundary {
                        root: workspace.path().to_path_buf(),
                        declared_paths: vec![path.clone()],
                    }),
                    ..Default::default()
                },
            );
            assert_eq!(
                evaluation.action,
                Action::Allow,
                "{path}: a workspace path must not trip the boundary: {}",
                evaluation.reason
            );
        }
    }

    /// An external root in the policy admits the path, exactly as the live
    /// denial's "no external root allows it" implies. Proves the projected
    /// `external_roots` reach the same guard the boundary entries do.
    #[test]
    fn an_external_root_in_the_policy_admits_a_declared_outside_path() {
        let workspace = tempfile::tempdir().expect("workspace");
        let outside = tempfile::tempdir().expect("outside");
        let outside_file = outside
            .path()
            .join("notes.md")
            .to_string_lossy()
            .into_owned();
        let policy = policy_document_from_json(&json!({
            "rules": [],
            "external_roots": [outside.path().to_string_lossy()],
        }));

        let evaluation = evaluate_permission_policy(
            &policy,
            &PolicyRequest {
                tool_name: "look".to_string(),
                args: json!({"path": outside_file}).as_object().cloned().unwrap(),
                // An external root admits reads only; an undeclared side
                // effect counts as a write there.
                policy_decision: json!({ "context": { "side_effect": "read_only" } })
                    .as_object()
                    .cloned(),
                workspace_boundary: Some(WorkspaceBoundary {
                    root: workspace.path().to_path_buf(),
                    declared_paths: vec![outside_file.clone()],
                }),
                ..Default::default()
            },
        );

        assert_eq!(evaluation.action, Action::Allow, "{}", evaluation.reason);
    }

    /// bc#9380, through `permissions explain` with the real evaluator: a
    /// declared external read root answers `allow` for a read and `deny` for a
    /// write on the same file, and a path outside every root is refused with
    /// the command that would grant it.
    ///
    /// Both supported evaluator receipts must identify the external root's
    /// read-only authority rather than an unrelated denial.
    #[test]
    fn explain_allows_a_read_and_refuses_a_write_under_a_declared_read_root() {
        let home = tempfile::tempdir().expect("home");
        let workspace = tempfile::tempdir().expect("workspace");
        let outside = tempfile::tempdir().expect("outside");
        let other = tempfile::tempdir().expect("other");
        let workspace_root = std::fs::canonicalize(workspace.path()).unwrap();
        let root = std::fs::canonicalize(outside.path()).unwrap();
        let file = root.join("service.py");
        std::fs::write(&file, "x = 1\n").unwrap();
        let other_file = std::fs::canonicalize(other.path())
            .unwrap()
            .join("notes.md");
        let user_policy = home.path().join("permission-policy.json");
        std::fs::write(
            &user_policy,
            serde_json::to_string(&json!({
                "version": 1,
                "rules": [],
                "external_roots": [root.to_string_lossy()],
            }))
            .unwrap(),
        )
        .unwrap();
        let _env = burin_tui_util::test_env::permission_policy(
            &user_policy,
            &home.path().join("workspace-trust.json"),
        );

        let explain_with = |tool: &str, path: &std::path::Path, side_effect: Option<&str>| {
            let path = path.to_string_lossy().into_owned();
            let mut args = vec!["--tool", tool, "--path", path.as_str()];
            if let Some(side_effect) = side_effect {
                args.extend(["--side-effect", side_effect]);
            }
            burin_tui_permissions::run_permissions_with_evaluator(
                &workspace_root.to_string_lossy(),
                &burin_tui_permissions::ActionArgs::new(
                    Some("explain".to_string()),
                    args.iter().map(|arg| arg.to_string()).collect(),
                ),
                evaluate_permission_policy,
                Some(TrustLevel::Trusted),
            )
            .expect("explain")
        };
        let explain = |tool: &str, path: &std::path::Path, side_effect: &str| {
            explain_with(tool, path, Some(side_effect))
        };

        let read = explain("look", &file, "read_only");
        assert_eq!(read["decision"]["action"], "allow", "{read}");

        let write = explain("edit", &file, "workspace_write");
        assert_eq!(write["decision"]["action"], "deny", "{write}");
        assert_external_read_root_authority(&write, &root);

        // As a person types it, with no `--side-effect`: each tool carries the
        // level it declares, as the live call does. Before, `look` explained
        // as "deny" here while the live `look` read the file.
        let bare_read = explain_with("look", &file, None);
        assert_eq!(bare_read["decision"]["action"], "allow", "{bare_read}");
        assert_eq!(
            bare_read["request"]["policyDecision"]["context"]["side_effect"], "read_only",
            "{bare_read}"
        );
        let bare_write = explain_with("edit", &file, None);
        assert_external_read_root_authority(&bare_write, &root);

        let elsewhere = explain("look", &other_file, "read_only");
        assert_eq!(elsewhere["decision"]["action"], "deny", "{elsewhere}");
        assert_eq!(
            elsewhere["decision"]["receipt"]["matched_rule"]["source"],
            harn_vm::orchestration::SOURCE_DEFAULT_EXTERNAL_PATH,
            "{elsewhere}"
        );
        let summary = elsewhere["summary"].to_string();
        assert!(
            summary.contains("permissions add-read-root"),
            "a boundary refusal must name the grant command: {summary}"
        );
        assert!(
            !read["summary"].to_string().contains("add-read-root"),
            "an allowed read needs no grant hint"
        );
    }

    fn assert_external_read_root_authority(write: &Value, root: &std::path::Path) {
        assert_eq!(write["decision"]["action"], "deny", "{write}");
        match write["decision"]["receipt"]["matched_rule"]["source"].as_str() {
            Some("rules") => assert_eq!(
                write["decision"]["rule"]["id"],
                format!("external-root-read-only:{}", root.to_string_lossy()),
                "the generated compatibility rule must refuse the write: {write}"
            ),
            Some(harn_vm::orchestration::SOURCE_DEFAULT_EXTERNAL_PATH) => {
                assert_eq!(
                    write["decision"]["receipt"]["matched_rule"]["id"], "external_root_read_only",
                    "Harn's external-root guard must refuse the write: {write}"
                );
                assert!(write["decision"]["rule"].is_null(), "{write}");
                assert!(
                    write["decision"]["receipt"]["context"]["external_roots"]
                        .as_array()
                        .expect("measured external roots")
                        .iter()
                        .any(|entry| {
                            let Some(path) = entry["path"].as_str() else {
                                return false;
                            };
                            // Harn receipts normalize macOS path aliases. Compare
                            // existing directory identity, while captured receipts
                            // can still name a directory that no longer exists.
                            let same_root = std::path::Path::new(path) == root
                                || match (std::fs::canonicalize(path), std::fs::canonicalize(root))
                                {
                                    (Ok(actual), Ok(expected)) => actual == expected,
                                    _ => false,
                                };
                            same_root && entry["access"] == "read"
                        }),
                    "the actual root must carry read-only authority: {write}"
                );
            }
            _ => panic!("an unrelated denial cannot prove the read-only root: {write}"),
        }
    }

    /// #9607: one resolved grant must cover every alias, including a new file.
    #[cfg(unix)]
    #[test]
    fn explain_preserves_read_only_authority_across_external_root_aliases() {
        let workspace = tempfile::tempdir().unwrap();
        let policy_home = tempfile::tempdir().unwrap();
        let user_policy = policy_home.path().join("permission-policy.json");
        let _env = burin_tui_util::test_env::permission_policy(
            &user_policy,
            &policy_home.path().join("workspace-trust.json"),
        );
        let outside = tempfile::tempdir().unwrap();
        let tmp = tempfile::tempdir_in("/tmp").unwrap();
        let other = tempfile::tempdir().unwrap();
        for broad in ["/private/etc", "/private/var/tmp"] {
            std::fs::write(
                &user_policy,
                serde_json::to_string(&json!({
                    "version": 1, "rules": [], "external_roots": [broad],
                }))
                .unwrap(),
            )
            .unwrap();
            let answer = burin_tui_permissions::run_permissions_with_evaluator(
                workspace.path().to_str().unwrap(),
                &burin_tui_permissions::ActionArgs::new(
                    Some("explain".into()),
                    vec![
                        "--tool".into(),
                        "look".into(),
                        "--side-effect".into(),
                        "read_only".into(),
                        "--path".into(),
                        format!("{broad}/new.txt"),
                        "--approval-mode".into(),
                        "auto".into(),
                    ],
                ),
                evaluate_permission_policy,
                Some(TrustLevel::Trusted),
            )
            .unwrap();
            assert_eq!(
                answer["decision"]["evaluator"], "harn.permission_policy_decision.v1",
                "{answer}"
            );
            assert_eq!(answer["decision"]["action"], "deny", "{answer}");
            assert_eq!(
                answer["decision"]["receipt"]["matched_rule"]["source"],
                harn_vm::orchestration::SOURCE_DEFAULT_EXTERNAL_PATH,
                "{answer}"
            );
        }
        for directory in [&outside, &tmp] {
            let real = std::fs::canonicalize(directory.path()).unwrap();
            let link = policy_home.path().join("alias");
            std::os::unix::fs::symlink(&real, &link).unwrap();
            let mut aliases = vec![directory.path().to_path_buf(), real.clone(), link.clone()];
            #[cfg(target_os = "macos")]
            if let Some(public) = real.to_str().unwrap().strip_prefix("/private") {
                aliases.push(std::path::PathBuf::from(public));
            }
            aliases.sort();
            aliases.dedup();
            std::fs::write(real.join("existing.txt"), "alias-proof").unwrap();
            for declared in &aliases {
                std::fs::write(
                    &user_policy,
                    serde_json::to_string(&json!({
                        "version": 1, "rules": [], "external_roots": [declared],
                    }))
                    .unwrap(),
                )
                .unwrap();
                for alias in &aliases {
                    for file in ["existing.txt", "new.txt"] {
                        for (tool, level, expected) in [
                            ("look", "read_only", "allow"),
                            ("edit", "workspace_write", "deny"),
                        ] {
                            let answer = burin_tui_permissions::run_permissions_with_evaluator(
                                workspace.path().to_str().unwrap(),
                                &burin_tui_permissions::ActionArgs::new(
                                    Some("explain".into()),
                                    vec![
                                        "--tool".into(),
                                        tool.into(),
                                        "--side-effect".into(),
                                        level.into(),
                                        "--path".into(),
                                        alias.join(file).to_str().unwrap().into(),
                                        "--approval-mode".into(),
                                        "auto".into(),
                                    ],
                                ),
                                evaluate_permission_policy,
                                Some(TrustLevel::Trusted),
                            )
                            .unwrap();
                            assert_eq!(
                                answer["decision"]["evaluator"],
                                "harn.permission_policy_decision.v1",
                                "{answer}"
                            );
                            assert_eq!(
                                answer["decision"]["action"], expected,
                                "declared={declared:?}, alias={alias:?}: {answer}"
                            );
                            if expected == "deny" {
                                assert_external_read_root_authority(&answer, &real);
                            }
                        }
                    }
                }
                for (tool, level) in [("look", "read_only"), ("edit", "workspace_write")] {
                    let answer = burin_tui_permissions::run_permissions_with_evaluator(
                        workspace.path().to_str().unwrap(),
                        &burin_tui_permissions::ActionArgs::new(
                            Some("explain".into()),
                            vec![
                                "--tool".into(),
                                tool.into(),
                                "--side-effect".into(),
                                level.into(),
                                "--path".into(),
                                other.path().join("ungranted.txt").to_str().unwrap().into(),
                                "--approval-mode".into(),
                                "auto".into(),
                            ],
                        ),
                        evaluate_permission_policy,
                        Some(TrustLevel::Trusted),
                    )
                    .unwrap();
                    assert_eq!(answer["decision"]["action"], "deny", "{answer}");
                    assert_eq!(
                        answer["decision"]["receipt"]["matched_rule"]["source"],
                        harn_vm::orchestration::SOURCE_DEFAULT_EXTERNAL_PATH,
                        "{answer}"
                    );
                }
            }
            std::fs::remove_file(link).unwrap();
        }
    }

    #[test]
    fn captured_harn152_read_root_receipt_identifies_the_actual_authority() {
        // Captured from candidate run 36849876541, where the write was denied
        // by Harn's native external-root guard rather than a projected rule.
        let receipt: Value = serde_json::from_str(include_str!(
            "../tests/fixtures/explain-read-root-harn152.json"
        ))
        .expect("captured candidate receipt");
        let root = std::path::Path::new("/tmp/.tmpp27mPa");
        assert_external_read_root_authority(&receipt, root);
        for (pointer, replacement) in [
            ("/decision/receipt/matched_rule/source", json!("unrelated")),
            ("/decision/receipt/matched_rule/id", json!("sensitive_path")),
            (
                "/decision/receipt/context/external_roots/0/path",
                json!("/tmp/other"),
            ),
            (
                "/decision/receipt/context/external_roots/0/access",
                json!("write"),
            ),
            ("/decision/action", json!("allow")),
        ] {
            let mut unrelated = receipt.clone();
            *unrelated
                .pointer_mut(pointer)
                .expect("measured receipt field") = replacement;
            assert!(
                std::panic::catch_unwind(|| assert_external_read_root_authority(&unrelated, root))
                    .is_err(),
                "incorrect authority at {pointer} must fail the same assertion"
            );
        }
    }

    #[test]
    fn harn_default_sensitive_path_guard_survives_projection() {
        let policy = policy_document_from_json(&json!({
            "rules": [],
            "allow_sensitive_paths": false
        }));
        let request = PolicyRequest {
            tool_name: "read_file".to_string(),
            args: json!({"path": ".env"}).as_object().unwrap().clone(),
            ..request("read_file")
        };

        let evaluation = evaluate_permission_policy(&policy, &request);

        assert_eq!(evaluation.action, Action::Deny);
        assert!(evaluation.rule.is_none());
        assert_eq!(
            evaluation.receipt["matched_rule"]["source"],
            "default_sensitive_path"
        );
    }
}
