//! bc#9611: a provider credential authenticates the run's own model calls and
//! reaches no process the run spawns.
//!
//! The engine-level test beside `session_grant_spec` proves Harn honours the
//! in-process audience for a grant built by hand. It cannot see whether the
//! headless driver hands the run's provider credentials to that audience at
//! all: a driver that passed an empty in-process list would leave it green and
//! put the key back in every child. This test drives the shipped binary with
//! provider I/O on, against a local OpenAI-compatible endpoint, so the key is
//! granted the way a real run grants it.
//!
//! | leg | expected |
//! |---|---|
//! | the model call carried the credential | the local provider saw it |
//! | `CEREBRAS_API_KEY` in the child | WITHHELD |
//! | `PATH` in the child | REACHED (a child ran and was handed an environment) |
//! | the run's own report | lists the credential under `granted_in_process` |
//!
//! The credential name is a real provider auth name on purpose. Harn's
//! sensitive-name denylist would strip it from a child unless the session
//! admitted it, and the defect was exactly that admission.

#![cfg(unix)]

use std::path::Path;
use std::time::Duration;

use serde_json::Value;

mod common;
#[path = "support/output_contract.rs"]
#[allow(dead_code)]
mod output_contract_support;

use common::{
    run_headless_with_env, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};
use output_contract_support::{
    spawn_local_openai_provider, write_credential_smoke_host_config,
    write_credential_smoke_provider_catalog, write_unknown_training_provider_catalog,
};

/// Not a credential. Distinctive so a leak into the envelope is greppable.
const CREDENTIAL: &str = "sk-test-burin-9611-dummy";

fn model_probe_arguments() -> Vec<&'static str> {
    vec![
        "--print-json",
        "agent",
        "--model",
        "credential-smoke",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--task",
        "Reply once, then finish.",
    ]
}

fn probe_pipeline() -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/provider_credential_child_probe.harn")
        .to_string_lossy()
        .into_owned()
}

fn environment_policy(envelope: &Value) -> Value {
    envelope
        .get("environment_policy")
        .cloned()
        .or_else(|| {
            envelope["turns"]
                .as_array()
                .and_then(|turns| turns.iter().find_map(|turn| turn.get("environment_policy")))
                .cloned()
        })
        .unwrap_or(Value::Null)
}

#[test]
fn a_provider_credential_authenticates_the_run_and_reaches_no_child_process() {
    let project = tempfile::Builder::new()
        .prefix("burin-9611-")
        .tempdir()
        .expect("project dir");
    let root = project.path().canonicalize().expect("canonical project");
    let catalog = write_credential_smoke_provider_catalog(&root);
    let (base_url, observations, _provider) = spawn_local_openai_provider(CREDENTIAL.to_string());
    let host_config = write_credential_smoke_host_config(&root, &base_url, true);

    let (stdout, code) = run_headless_with_env(
        &root,
        &model_probe_arguments(),
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (
                "HARN_HOST_PROVIDERS_CONFIG",
                host_config.to_string_lossy().into_owned(),
            ),
            // Closing the durable stores must not close the environment key (bc#10913).
            ("BURIN_SKIP_KEYCHAIN", "1".to_string()),
            ("BURIN_PIPELINE", probe_pipeline()),
            ("CEREBRAS_BASE_URL", base_url),
            ("CEREBRAS_API_KEY", CREDENTIAL.to_string()),
        ],
    );

    assert!(
        !stdout.contains(CREDENTIAL),
        "the run's own output must never carry the credential"
    );
    assert_eq!(code, 0, "the probe run failed: {stdout}");
    let envelope: Value = serde_json::from_str(stdout.trim()).expect("headless JSON result");
    let observation = observations
        .recv_timeout(Duration::from_secs(2))
        .expect("the run's model call must reach the local provider");
    assert!(
        observation.reached_chat_endpoint && observation.authorized,
        "the run's model call must still authenticate with the credential: {observation:?}"
    );

    let report = envelope["assistant_text"].as_str().unwrap_or_default();
    assert!(
        report.contains("PATH=REACHED"),
        "no child reported a granted name, so the credential reading proves nothing: {report:?}"
    );
    assert!(
        report.contains("CEREBRAS_API_KEY=WITHHELD"),
        "the provider credential reached a child the run spawned: {report:?}"
    );
    let in_process = environment_policy(&envelope)["granted_in_process"].clone();
    assert!(
        in_process
            .as_array()
            .is_some_and(|names| names.iter().any(|name| name == "CEREBRAS_API_KEY")),
        "the run's report must name the credential as granted in process: {in_process}"
    );
}

#[test]
fn undeclared_loopback_training_is_refused_before_provider_transport() {
    let project = tempfile::tempdir().expect("private model probe project");
    let root = project.path().canonicalize().expect("canonical project");
    let home = common::provision_hermetic_burin_home(&root);
    burin_tui_util::config_file::update_subtree(
        &home.join("config.json"),
        &["privacy"],
        |profile: &mut burin_tui_util::privacy_profile::PrivacyProfile| {
            *profile = burin_tui_util::privacy_profile::PrivacyProfile {
                inference_reach: burin_tui_util::privacy_profile::InferenceReach::AnyHosted,
                allow_training_discounts: false,
            };
        },
    )
    .expect("set the saved privacy profile");
    let catalog = write_unknown_training_provider_catalog(&root);
    let (base_url, observations, _provider) = spawn_local_openai_provider(CREDENTIAL.to_string());
    let host_config = write_credential_smoke_host_config(&root, &base_url, false);
    let (stdout, code) = run_headless_with_env(
        &root,
        &model_probe_arguments(),
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (
                "HARN_HOST_PROVIDERS_CONFIG",
                host_config.to_string_lossy().into_owned(),
            ),
            ("BURIN_PIPELINE", probe_pipeline()),
            ("FIXTURE_UNDECLARED_BASE_URL", base_url),
            ("CEREBRAS_API_KEY", CREDENTIAL.to_string()),
        ],
    );
    let result: Value = serde_json::from_str(stdout.trim()).expect("headless JSON result");
    assert_ne!(code, 0, "undeclared training must refuse: {result}");
    assert_eq!(
        result["governing_rule"],
        "inference_boundary.training_unknown"
    );
    assert_eq!(result["completed"], false);
    assert!(
        observations.try_recv().is_err(),
        "a refused request reached the provider"
    );
}

#[test]
fn the_embedded_host_floor_refuses_a_model_before_provider_transport() {
    let project = tempfile::tempdir().expect("private model probe project");
    let root = project.path().canonicalize().expect("canonical project");
    let home = common::provision_hermetic_burin_home(&root);
    let config = home.join("config.json");
    let catalog = write_credential_smoke_provider_catalog(&root);
    let (base_url, observations, _provider) = spawn_local_openai_provider(CREDENTIAL.to_string());
    let host_config = write_credential_smoke_host_config(&root, &base_url, true);
    let environment = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().into_owned(),
        ),
        (
            "HARN_HOST_PROVIDERS_CONFIG",
            host_config.to_string_lossy().into_owned(),
        ),
        ("BURIN_SKIP_KEYCHAIN", "0".to_string()),
        ("BURIN_PIPELINE", probe_pipeline()),
        ("CEREBRAS_BASE_URL", base_url),
        ("CEREBRAS_API_KEY", CREDENTIAL.to_string()),
    ];
    let (allowed, code) =
        run_headless_with_env(&root, &model_probe_arguments(), None, &environment);
    assert_eq!(code, 0, "the allowed model must execute: {allowed}");
    let observed: Vec<_> = observations.try_iter().collect();
    assert!(
        !observed.is_empty(),
        "a zero-request refusal needs an actual allowed control"
    );
    assert!(observed
        .iter()
        .all(|request| request.reached_chat_endpoint && request.authorized));

    burin_tui_util::config_file::update_subtree(
        &config,
        &["privacy"],
        |profile: &mut burin_tui_util::privacy_profile::PrivacyProfile| {
            *profile = strict_profile();
        },
    )
    .expect("tighten saved machine profile");
    let (refused, code) =
        run_headless_with_env(&root, &model_probe_arguments(), None, &environment);
    assert_ne!(code, 0, "the stricter host floor must refuse: {refused}");
    assert!(
        refused.contains("inference_boundary.local_only"),
        "{refused}"
    );
    assert!(
        observations.try_iter().next().is_none(),
        "a forbidden model reached provider transport"
    );
    assert_eq!(
        burin_tui_util::privacy_profile::load_from_path(&config).expect("retained profile"),
        Some(strict_profile()),
        "fixture provisioning must not widen an explicitly strict profile",
    );
}

fn strict_profile() -> burin_tui_util::privacy_profile::PrivacyProfile {
    burin_tui_util::privacy_profile::PrivacyProfile {
        inference_reach: burin_tui_util::privacy_profile::InferenceReach::LocalOnly,
        allow_training_discounts: false,
    }
}

#[test]
fn fixture_provisioning_preserves_damaged_privacy_authority() {
    let project = tempfile::tempdir().expect("private fixture project");
    let home = common::provision_hermetic_burin_home(project.path());
    let config = home.join("config.json");
    let malformed = r#"{"privacy":{"inferenceReach":"unknown","allowTrainingDiscounts":false}}"#;
    std::fs::write(&config, malformed).expect("write damaged fixture profile");
    common::provision_hermetic_burin_home(project.path());
    assert!(burin_tui_util::privacy_profile::load_from_path(&config).is_err());
    let retained: Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    assert_eq!(retained["privacy"]["inferenceReach"], "unknown");
}
