//! bc#6486: the permission policy the host projects into
//! `runtime.pipeline_input`, and the approval mode that rides with it.

use super::*;

/// No rules and no trusted folders, whatever this computer has saved and
/// whatever another test points the same names at.
fn own_user_policy() -> (TempDir, EnvGuard) {
    let home = TempDir::new().unwrap();
    let env = burin_tui_util::test_env::permission_policy(
        &home.path().join("permission-policy.json"),
        &home.path().join("workspace-trust.json"),
    );
    (home, env)
}

/// bc#6486. The whole defect was that this key was absent: `agent-loop.harn`
/// only folds `input.approval_policy` into its model policy when it is a dict,
/// so without it Harn evaluated an empty rule set, every tool took the allow
/// default, nothing reached `ask`, and the user's deny rules never fired.
///
/// Asserting the key exists is not enough — an empty document would also be a
/// dict. This asserts the user's own rule is carried, and that the workspace
/// layer and the mode overlay ride along.
#[test]
fn pipeline_input_projects_the_merged_approval_policy() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let workspace_policy = dir.path().join(".burin/permission-policy.json");
    std::fs::create_dir_all(workspace_policy.parent().unwrap()).unwrap();
    std::fs::write(
        &workspace_policy,
        json!({
            "rules": [
                { "id": "deny-on-edit", "action": "deny", "match": { "tool": "edit" } }
            ]
        })
        .to_string(),
    )
    .unwrap();

    let r = responder(dir.path());
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    let policy = &input["approval_policy"];
    assert!(
        policy.is_object(),
        "approval_policy must be a dict: {policy}"
    );

    let rule_ids: Vec<&str> = policy["rules"]
        .as_array()
        .expect("rules array")
        .iter()
        .filter_map(|rule| rule["id"].as_str())
        .collect();
    // An untrusted scratch workspace also contributes Harn's read-only guard,
    // which is the other rule the reporter saw agree and then not fire.
    assert!(
        rule_ids.contains(&"workspace-untrusted-read-only"),
        "untrusted-workspace guard must reach Harn: {rule_ids:?}"
    );

    // Trusting the workspace lets its own rules through; deny survives the
    // trusted-layer filter (only `allow` is stripped there).
    let trusted = responder(dir.path());
    trusted
        .session_controls()
        .set_approval_mode(burin_tui_permissions::permission_policy::ApprovalMode::Prompt);
    let input = host_call(&trusted, "runtime.pipeline_input", json!({}));
    let rule_ids: Vec<&str> = input["approval_policy"]["rules"]
        .as_array()
        .expect("rules array")
        .iter()
        .filter_map(|rule| rule["id"].as_str())
        .collect();
    assert!(
        rule_ids.contains(&"mode-prompt-all"),
        "the live approval mode must reach the projected policy: {rule_ids:?}"
    );
}

/// The headless trust acknowledgement must reach the policy Harn actually
/// reads, while leaving independent rules untouched. This uses
/// `runtime.pipeline_input` rather than calling the policy builder directly so
/// a dropped HostConfig projection cannot pass vacuously.
#[test]
fn explicit_workspace_trust_reaches_the_harn_policy_projection() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let workspace_policy = dir.path().join(".burin/permission-policy.json");
    std::fs::create_dir_all(workspace_policy.parent().unwrap()).unwrap();
    std::fs::write(
        &workspace_policy,
        json!({
            "rules": [
                { "id": "keep-this-deny", "action": "deny", "match": { "tool": "edit" } }
            ]
        })
        .to_string(),
    )
    .unwrap();

    let untrusted = responder(dir.path());
    let untrusted_input = host_call(&untrusted, "runtime.pipeline_input", json!({}));
    let untrusted_ids: Vec<&str> = untrusted_input["approval_policy"]["rules"]
        .as_array()
        .expect("rules")
        .iter()
        .filter_map(|rule| rule["id"].as_str())
        .collect();
    assert!(untrusted_ids.contains(&"workspace-untrusted-read-only"));
    assert!(
        !untrusted_ids.contains(&"keep-this-deny"),
        "an untrusted workspace must not load its local policy"
    );

    let trusted = BurinHostResponder::with_config(
        dir.path(),
        HostConfig {
            explicit_workspace_trust: Some(
                burin_tui_permissions::permission_policy::TrustLevel::Trusted,
            ),
            ..HostConfig::default()
        },
    );
    let trusted_input = host_call(&trusted, "runtime.pipeline_input", json!({}));
    let trusted_ids: Vec<&str> = trusted_input["approval_policy"]["rules"]
        .as_array()
        .expect("rules")
        .iter()
        .filter_map(|rule| rule["id"].as_str())
        .collect();
    assert!(
        !trusted_ids.contains(&"workspace-untrusted-read-only"),
        "explicit trust must remove the untrusted-only guard: {trusted_ids:?}"
    );
    assert!(
        trusted_ids.contains(&"keep-this-deny"),
        "explicit trust must not erase unrelated workspace policy: {trusted_ids:?}"
    );
}

/// The injected policy maps persisted provenance onto Harn's typed authority,
/// while withholding timestamps and portable approval-memory metadata.
#[test]
fn projected_policy_carries_no_persistence_only_rule_fields() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    // `prompt` contributes `mode-prompt-all`, which is sourced
    // `burin-approval-mode`; an untrusted scratch workspace contributes the
    // sourced `workspace-untrusted-read-only`. Both would have tripped Harn.
    r.session_controls()
        .set_approval_mode(burin_tui_permissions::permission_policy::ApprovalMode::Prompt);

    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    let rules = input["approval_policy"]["rules"]
        .as_array()
        .expect("rules array")
        .clone();
    assert!(
        rules.len() >= 2,
        "expected the sourced mode + untrusted rules: {rules:?}"
    );

    for rule in &rules {
        let keys: Vec<&str> = rule
            .as_object()
            .expect("rule object")
            .keys()
            .map(String::as_str)
            .collect();
        assert!(
            !keys.contains(&"created_at"),
            "created_at is persistence-only: {keys:?}"
        );
        assert!(
            ["policy", "mode", "user"].contains(&rule["source"].as_str().expect("typed source")),
            "persisted provenance must become Harn authority: {rule}"
        );
        assert!(keys.contains(&"id") && keys.contains(&"action") && keys.contains(&"match"));
    }

    // The persisted shape must still carry `source` — this is a wire/disk
    // split, not a deletion. Approval memory and the settings UI depend on it.
    let persisted = burin_tui_permissions::build_effective_policy_without_path_approval_memory(
        &dir.path().to_string_lossy(),
        burin_tui_permissions::permission_policy::ApprovalMode::Prompt,
        None,
    )
    .to_json();
    let sourced = persisted["rules"]
        .as_array()
        .expect("rules")
        .iter()
        .filter(|rule| rule.get("source").is_some())
        .count();
    assert!(sourced >= 2, "persisted rules must keep their source");
}

/// bc#6485 §5.5. A wildcard `allow` the level rejects must be **absent from the
/// injected document**, not merely refused by some later reader of it.
///
/// This asserts through `runtime.pipeline_input` — the production payload
/// assembly — rather than by re-deriving the merge, because that is the only
/// place the claim is about. Harn short-circuits `allow` inside the VM and
/// never asks the host about one, so a rule the host "would have refused" but
/// still shipped is a rule that takes effect.
///
/// The `always` arm is the live control. Without it, a test that never saw the
/// rule for any reason (wrong home, unread policy file, empty projection) would
/// read exactly like a working gate.
#[test]
fn a_gated_wildcard_allow_is_absent_from_the_injected_policy() {
    fn injected_rule_ids(level: &str) -> Vec<String> {
        let env = EnvGuard::new(&["BURIN_HOME"]);
        let home = TempDir::new().unwrap();
        std::fs::write(
            home.path().join("config.json"),
            json!({ "permissions": { "wildcardRules": level } }).to_string(),
        )
        .unwrap();
        std::fs::write(
            home.path().join("permission-policy.json"),
            json!({
                "rules": [
                    { "id": "user-allow-everything", "action": "allow", "match": { "tool": "*" } },
                    { "id": "user-allow-edit", "action": "allow", "match": { "tool": "edit" } }
                ]
            })
            .to_string(),
        )
        .unwrap();
        env.set("BURIN_HOME", home.path());

        // A scratch workspace carries no trust record, so it is untrusted —
        // the arm where `trustedOnly` and `always` must disagree.
        let project = TempDir::new().unwrap();
        let r = responder(project.path());
        let input = host_call(&r, "runtime.pipeline_input", json!({}));
        input["approval_policy"]["rules"]
            .as_array()
            .expect("injected rules array")
            .iter()
            .filter_map(|rule| rule["id"].as_str().map(str::to_string))
            .collect()
    }

    let honored = injected_rule_ids("always");
    assert!(
        honored.contains(&"user-allow-everything".to_string()),
        "control failed: the wildcard never reached the injected document at all, \
         so this test cannot tell a working gate from a broken fixture: {honored:?}"
    );

    let gated = injected_rule_ids("trustedOnly");
    assert!(
        !gated.contains(&"user-allow-everything".to_string()),
        "the wildcard survived into the injected document in an untrusted \
         workspace: {gated:?}"
    );
    assert!(
        gated.contains(&"user-allow-edit".to_string()),
        "the gate dropped a narrow rule it has no business touching: {gated:?}"
    );
}

/// bc#8365. `--sandbox-profile unrestricted` documents that it removes OS
/// confinement AND workspace path scoping, so an operator who selects it holds
/// their own authority over paths outside the workspace. The approval policy
/// never learned that: it is built from the project root, the approval mode and
/// the trust ledger, none of which change with the profile, so
/// `allow_external_paths` stayed false and Harn refused an outside path under
/// `default_external_path` while the same run's receipt reported
/// `confinement: disabled` and operator authority on reads.
///
/// Asserted through `runtime.pipeline_input`, the production payload assembly,
/// because that is the document Harn actually evaluates. Deriving the answer
/// from the policy builder would test a function no refusal consults.
///
/// The confined arm is the direction control, and it carries the whole proof:
/// a projection that hard-coded `true` would satisfy the first assertion alone.
#[test]
fn the_unconfined_profile_grants_the_approval_policy_authority_outside_the_workspace() {
    fn projected(external_path_authority: bool) -> Value {
        let dir = TempDir::new().unwrap();
        let responder = BurinHostResponder::with_config(
            dir.path().to_string_lossy().into_owned(),
            crate::HostConfig {
                external_path_authority,
                ..Default::default()
            },
        );
        host_call(&responder, "runtime.pipeline_input", json!({}))
    }

    let (_home, _env) = own_user_policy();
    let unconfined = projected(true);
    let policy = &unconfined["approval_policy"];
    assert!(
        policy.is_object(),
        "the projection must still be a document: {policy}"
    );
    assert_eq!(
        policy["allow_external_paths"],
        json!(true),
        "an unconfined profile must carry its own path authority into the evaluator: {policy}"
    );

    let confined = projected(false);
    let confined_policy = &confined["approval_policy"];
    assert_ne!(
        confined_policy["allow_external_paths"],
        json!(true),
        "a confining profile must NOT widen the approval policy: {confined_policy}"
    );
}

/// bc#8953. The untrusted-workspace refusal is a dead end mid-turn: a `deny`
/// never raises a permission request, so the per-request seam — the only place
/// a grant given while the turn runs can enter — is never reached, and the
/// turn's policy was frozen when it started. Projecting the rule as `ask` on
/// the surface that can answer it is what lets the turn continue.
///
/// The pair is the point. Both halves read the SAME rule out of the SAME
/// assembly, so a projection that stopped applying the rewrite, or applied it
/// to everyone, fails one of them.
fn untrusted_rule_action(input: &Value) -> Option<String> {
    input["approval_policy"]["rules"]
        .as_array()?
        .iter()
        .find(|rule| {
            rule["id"].as_str()
                == Some(burin_tui_permissions::permission_policy::UNTRUSTED_WORKSPACE_RULE_ID)
        })
        .and_then(|rule| rule["action"].as_str())
        .map(str::to_string)
}

#[test]
fn an_interactive_surface_is_asked_to_trust_the_workspace_instead_of_being_refused() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let r = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            interactive_user_present: true,
            ..HostConfig::default()
        },
    );
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(
        untrusted_rule_action(&input).as_deref(),
        Some("ask"),
        "a person at a terminal can answer the trust question, so it must be asked: {}",
        input["approval_policy"]
    );
    // The pipeline keeps the reviewer off this question by this marker, not
    // the id (#12386); without it the reviewer answers the trust question.
    let marked: Vec<&Value> = input["approval_policy"]["rules"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|rule| {
            rule["approval"]["metadata"]["authority"].as_str()
                == Some(burin_tui_permissions::permission_policy::WORKSPACE_TRUST_AUTHORITY)
        })
        .collect();
    assert_eq!(
        marked.len(),
        1,
        "only the trust overlay carries the marker: {}",
        input["approval_policy"]
    );
    assert_eq!(
        marked[0]["id"].as_str(),
        Some(burin_tui_permissions::permission_policy::UNTRUSTED_WORKSPACE_RULE_ID)
    );
}

#[test]
fn a_headless_surface_keeps_the_untrusted_workspace_refusal() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    // The default config is the headless posture: no interactive user.
    let r = responder(dir.path());
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(
        untrusted_rule_action(&input).as_deref(),
        Some("deny"),
        "nothing can answer an ask here, so the refusal must stand and keep its wording: {}",
        input["approval_policy"]
    );
}

/// The hole this gate exists to close. `allow_all` answers every `ask` yes
/// without consulting anything, so raising the refusal to `ask` for it would
/// silently grant an untrusted workspace every mutating call it makes.
#[test]
fn an_answer_everything_resolver_does_not_turn_the_refusal_into_a_question() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let r = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            interactive_user_present: true,
            ..HostConfig::default()
        },
    );
    r.controls.set_approval_resolver(
        burin_tui_permissions::permission_policy::ApprovalResolver::AllowAll,
    );
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(
        untrusted_rule_action(&input).as_deref(),
        Some("deny"),
        "a resolver that says yes to everything must never be handed this question: {}",
        input["approval_policy"]
    );
}

#[test]
fn invocation_read_roots_reach_live_approval_policy_without_persisting() {
    let (_home, _env) = own_user_policy();
    let dir = TempDir::new().unwrap();
    let outside = TempDir::new().unwrap();
    let root = burin_tui_permissions::permission_policy::resolve_external_read_root(
        dir.path(),
        outside.path().to_str().unwrap(),
    )
    .unwrap();
    let responder = BurinHostResponder::with_config(
        dir.path().to_string_lossy().into_owned(),
        crate::HostConfig {
            external_read_roots: vec![root.clone()],
            ..Default::default()
        },
    );
    let input = host_call(&responder, "runtime.pipeline_input", json!({}));
    let policy = &input["approval_policy"];
    assert!(policy["external_roots"]
        .as_array()
        .unwrap()
        .contains(&json!(root)));
    let rule = policy["rules"]
        .as_array()
        .unwrap()
        .iter()
        .find(|rule| rule["id"] == format!("external-root-read-only:{root}"))
        .unwrap();
    assert_eq!(rule["action"], "deny");
    assert_eq!(rule["match"]["side_effect"], json!(["workspace_write"]));
    let fresh = BurinHostResponder::with_config(
        dir.path().to_string_lossy().into_owned(),
        crate::HostConfig::default(),
    );
    let fresh_input = host_call(&fresh, "runtime.pipeline_input", json!({}));
    assert!(!fresh_input["approval_policy"]["external_roots"]
        .to_string()
        .contains(&root));
}
