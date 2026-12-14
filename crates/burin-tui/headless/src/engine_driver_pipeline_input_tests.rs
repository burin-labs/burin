//! Pipeline-input overlay and prepared-verifier authority tests.

use super::*;
// Named directly rather than through the glob: the parent re-exports only what
// its own code calls, and the library never calls this one. Importing it there
// to satisfy the glob would be an unused import in a non-test build, which the
// lint denies.
use super::pipeline_input_overlay::{
    declared_model_call_providers, pipeline_input_overlay_from_str,
};
use serde_json::json;

#[test]
fn parses_pipeline_input_overlay_json_object() {
    let overlay = pipeline_input_overlay_from_str(
        r#"{"auto_compact":{"token_threshold":12000},"request_model_compaction":true}"#,
    )
    .unwrap();
    assert_eq!(overlay["auto_compact"]["token_threshold"], json!(12_000));
    assert_eq!(overlay["request_model_compaction"], json!(true));
    assert!(pipeline_input_overlay_from_str("").unwrap().is_empty());
    assert!(pipeline_input_overlay_from_str("[]").is_err());
}

#[test]
fn runtime_pipeline_input_overlay_overrides_env_overlay() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let _guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    std::env::set_var(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"web_tools_enabled":true,"request_model_compaction":true}"#,
    );
    let overlay = pipeline_input_overlay_for_runtime(
        Map::from_iter([("web_tools_enabled".to_string(), json!(false))]),
        None,
        EscapingLabelPolicy::default(),
    )
    .unwrap();
    assert_eq!(overlay["web_tools_enabled"], json!(false));
    assert_eq!(overlay["request_model_compaction"], json!(true));
}

#[test]
fn declared_provider_uses_effective_pipeline_input() {
    let project_root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../..");
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"smart_model":"gpt-5.4-mini","smart_provider":"openai"}"#,
    );
    let providers = declared_model_call_providers(
        &Map::from_iter([
            (
                "review_verifier_model".to_string(),
                json!("claude-sonnet-4-6"),
            ),
            ("review_verifier_provider".to_string(), json!("anthropic")),
        ]),
        project_root,
    )
    .unwrap();
    assert_eq!(providers, vec!["anthropic", "openai"]);
    assert!(declared_model_call_providers(
        &Map::from_iter([("smart_model".to_string(), json!("")),]),
        project_root
    )
    .unwrap()
    .is_empty());
}

#[test]
fn review_verifier_declares_only_its_configured_provider() {
    let project_root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../..");
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set("BURIN_HEADLESS_PIPELINE_INPUT_JSON", "{}");
    assert!(declared_model_call_providers(&Map::new(), project_root)
        .unwrap()
        .is_empty());
    let providers = declared_model_call_providers(
        &Map::from_iter([
            (
                "review_verifier_model".to_string(),
                json!("claude-sonnet-4-6"),
            ),
            ("review_verifier_provider".to_string(), json!("anthropic")),
        ]),
        project_root,
    )
    .unwrap();
    assert_eq!(providers, vec!["anthropic"]);
}

#[test]
fn bare_review_verifier_alias_declares_its_catalog_provider() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set("BURIN_HEADLESS_PIPELINE_INPUT_JSON", "{}");
    let project_root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../..");
    let providers = declared_model_call_providers(
        &Map::from_iter([("review_verifier_model".to_string(), json!("gpt-5.6-luna"))]),
        project_root,
    )
    .unwrap();
    assert_eq!(providers, vec!["openai"]);

    let unknown = declared_model_call_providers(
        &Map::from_iter([(
            "review_verifier_model".to_string(),
            json!("gpt-5.6-luna-typo"),
        )]),
        project_root,
    );
    assert!(
        unknown.is_err(),
        "an unknown bare reviewer must fail before authority preparation"
    );
}

/// An explicit smart-escalation target is a model call the run may make, so
/// its provider is authorized before the prompt like a reviewer pin. Falsifier:
/// drop the smart pair from the declaration and neither provider is listed.
#[test]
fn an_explicit_smart_target_declares_its_provider() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set("BURIN_HEADLESS_PIPELINE_INPUT_JSON", "{}");
    let project_root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../..");
    let pinned = declared_model_call_providers(
        &Map::from_iter([
            ("smart_model".to_string(), json!("claude-sonnet-4-6")),
            ("smart_provider".to_string(), json!("anthropic")),
        ]),
        project_root,
    )
    .unwrap();
    assert_eq!(pinned, vec!["anthropic"]);
    let bare = declared_model_call_providers(
        &Map::from_iter([("smart_model".to_string(), json!("gpt-5.6-luna"))]),
        project_root,
    )
    .unwrap();
    assert_eq!(
        bare,
        vec!["openai"],
        "a bare smart model resolves through the catalog"
    );
}

#[test]
fn active_prepared_run_overwrites_an_ambient_verifier_authority_replay() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let _guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    std::env::set_var(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"verifier_authority":{"intent_id":"stale","command_sha256":"sha256:stale"}}"#,
    );
    let authority = PreparedVerifierAuthority {
        intent_id: "headless-fresh".into(),
        lease_fingerprint: "blake3:fresh-lease".into(),
        plan_fingerprint: "blake3:fresh-plan".into(),
        workspace_root: "/workspace".into(),
        sandbox_profile: "worktree".to_string(),
    };
    let overlay = pipeline_input_overlay_for_runtime(
        Map::from_iter([("verify_command".to_string(), json!("pnpm test | tail -20"))]),
        Some(&authority),
        EscapingLabelPolicy::default(),
    )
    .unwrap();
    let binding = &overlay["verifier_authority"];
    assert_eq!(binding["intent_id"], "headless-fresh");
    assert_eq!(binding["lease_fingerprint"], "blake3:fresh-lease");
    assert_eq!(binding["sandbox_profile"], "worktree");
    assert_eq!(binding["command"], "pnpm test | tail -20");
    assert_eq!(binding["workspace_root"], "/workspace");
}

#[test]
fn active_prepared_run_binds_an_env_declared_verifier() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let _guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    std::env::set_var(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"verify_command":"printf verifier-ok"}"#,
    );
    let authority = PreparedVerifierAuthority {
        intent_id: "headless-fresh".into(),
        lease_fingerprint: "blake3:fresh-lease".into(),
        plan_fingerprint: "blake3:fresh-plan".into(),
        workspace_root: "/workspace".into(),
        sandbox_profile: "worktree".to_string(),
    };

    let overlay = pipeline_input_overlay_for_runtime(
        Map::new(),
        Some(&authority),
        EscapingLabelPolicy::default(),
    )
    .unwrap();

    assert_eq!(overlay["verify_command"], "printf verifier-ok");
    assert_eq!(overlay["verifier_authority"]["intent_id"], "headless-fresh");
}

/// An eval case's declaration survives the merge.
///
/// The case this pins is the one #9166 measured: the eval launcher delivers
/// the verifier and the declaration through the pipeline-input overlay, never
/// as a flag, and the headless side's own answer used to overwrite both. The
/// declared value here is the OPPOSITE of what this verifier derives, so a
/// pass cannot come from the derivation agreeing by accident.
#[test]
fn an_eval_declaration_survives_the_runtime_merge() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"verify_command":"cargo fmt --check","needs_link":true}"#,
    );

    let overlay =
        pipeline_input_overlay_for_runtime(Map::new(), None, EscapingLabelPolicy::default())
            .unwrap();

    assert_eq!(overlay["needs_link"], json!(true));
    assert_eq!(overlay["needs_link_reason"], json!("required"));
}

/// The negative control for the case above: the same verifier with no
/// declaration must derive its own answer, so the assertion above measures the
/// declaration rather than the default.
#[test]
fn an_eval_verifier_without_a_declaration_derives_its_own_answer() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"verify_command":"cargo fmt --check"}"#,
    );

    let overlay =
        pipeline_input_overlay_for_runtime(Map::new(), None, EscapingLabelPolicy::default())
            .unwrap();

    assert_eq!(overlay["needs_link"], json!(false));
    assert_eq!(overlay["needs_link_reason"], json!("derived_non_linking"));
}

/// The defect itself, stated as a test: an eval verifier that DOES link must
/// reach the probe. This is what reported `no_verifier` before #9166, so a run
/// that needed a linker was never asked whether it had one.
#[test]
fn an_eval_verifier_that_links_is_no_longer_reported_as_no_verifier() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.set(
        "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
        r#"{"verify_command":"cargo test"}"#,
    );

    let overlay =
        pipeline_input_overlay_for_runtime(Map::new(), None, EscapingLabelPolicy::default())
            .unwrap();

    assert_eq!(overlay["needs_link"], json!(true));
    assert_ne!(overlay["needs_link_reason"], json!("no_verifier"));
}

/// A run with neither channel still resolves, because the consumer reads a
/// decision rather than an absence.
#[test]
fn neither_channel_resolves_to_nobody_asked() {
    let _lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let guard = EnvGuard::new(&["BURIN_HEADLESS_PIPELINE_INPUT_JSON"]);
    guard.remove("BURIN_HEADLESS_PIPELINE_INPUT_JSON");

    let overlay =
        pipeline_input_overlay_for_runtime(Map::new(), None, EscapingLabelPolicy::default())
            .unwrap();

    assert_eq!(overlay["needs_link"], json!(false));
    assert_eq!(overlay["needs_link_reason"], json!("no_verifier"));
}
