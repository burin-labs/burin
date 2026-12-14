//! `--llm-mock-record` then `--llm-mock` through the real headless agent path.
//!
//! Lives under `tests/support/` as a child of `output_contract`, which owns the
//! local provider this needs and is near the Rust new-file line cap.

use serde_json::{json, Value};

use super::common::{
    run_headless_with_env, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};
use super::output_contract_support::{
    spawn_local_openai_provider, write_credential_smoke_host_config,
    write_credential_smoke_provider_catalog,
};

const PROVIDER_ANSWER: &str = "Credential reference resolved.";

pub(super) fn headless_prompt_resolves_staged_provider_credential_without_interactive_ui() {
    let project = super::tempdir();
    let catalog = write_credential_smoke_provider_catalog(&project);
    let credential = "synthetic-headless-provider-credential";
    let (base_url, observations, _provider) = spawn_local_openai_provider(credential.to_string());
    let host_config = write_credential_smoke_host_config(&project, &base_url, true);

    let catalog = catalog.to_string_lossy().to_string();
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "credential-smoke",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--task",
            "Reply once, then finish.",
        ],
        None,
        &[
            ("BURIN_PROVIDER_CATALOG", catalog),
            (
                "HARN_HOST_PROVIDERS_CONFIG",
                host_config.to_string_lossy().into_owned(),
            ),
            ("BURIN_SKIP_KEYCHAIN", "0".to_string()),
            ("BURIN_PIPELINE", super::credential_smoke_pipeline()),
            ("CEREBRAS_BASE_URL", base_url),
            ("CEREBRAS_API_KEY", credential.to_string()),
        ],
    );

    assert_eq!(code, 0, "headless credential smoke failed: {stdout}");
    assert!(
        !stdout.contains(credential),
        "headless output must never expose provider credential material"
    );
    let value = super::parse_stdout(&stdout);
    assert_eq!(value["completed"], json!(true), "{value}");
    assert!(
        value["assistant_text"]
            .as_str()
            .is_some_and(|text| text.contains(PROVIDER_ANSWER)),
        "the local provider response must reach the terminal headless result: {value}"
    );
    let observation = observations
        .recv_timeout(std::time::Duration::from_secs(2))
        .expect("the local provider must observe one prompt request");
    assert!(
        observation.reached_chat_endpoint,
        "the headless prompt must reach the configured provider chat endpoint"
    );
    assert_eq!(
        observation.request_path,
        "post /v1/chat/completions http/1.1"
    );
    assert!(
        observation.authorized,
        "Harn must resolve the staged opaque reference before provider dispatch"
    );
}

/// A recording is the canonical versioned fixture, the document a
/// `liveAfterCalls` header extends (burin-labs/harn#8931), and a later run
/// replays it with no key and no provider request.
#[test]
fn a_recorded_headless_run_replays_as_a_versioned_fixture_without_the_provider() {
    let project = super::tempdir();
    let catalog = write_credential_smoke_provider_catalog(&project)
        .to_string_lossy()
        .into_owned();
    let credential = "synthetic-record-provider-credential";
    let (base_url, observations, _provider) = spawn_local_openai_provider(credential.to_string());
    let host_config = write_credential_smoke_host_config(&project, &base_url, true);
    let fixture = project.join("recorded.jsonl");
    let fixture_arg = fixture.to_string_lossy().into_owned();
    let run = |mock_flag: &str, env: &[(&str, String)]| {
        let (stdout, code) = run_headless_with_env(
            &project,
            &[
                "--print-json",
                "agent",
                "--model",
                "credential-smoke",
                "--approve",
                "auto",
                "--no-web",
                "--timeout",
                AGENT_TEST_TIMEOUT_SECONDS,
                "--inactivity-timeout",
                AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
                mock_flag,
                &fixture_arg,
                "--task",
                "Reply once, then finish.",
            ],
            None,
            env,
        );
        assert_eq!(code, 0, "{mock_flag} run failed: {stdout}");
        let value = super::parse_stdout(&stdout);
        assert_eq!(value["completed"], json!(true), "{value}");
        assert!(
            value["assistant_text"]
                .as_str()
                .is_some_and(|text| text.contains(PROVIDER_ANSWER)),
            "{mock_flag} must end with the provider's recorded answer: {value}"
        );
    };
    let shared = [
        ("BURIN_PROVIDER_CATALOG", catalog),
        (
            "HARN_HOST_PROVIDERS_CONFIG",
            host_config.to_string_lossy().into_owned(),
        ),
        ("BURIN_PIPELINE", super::credential_smoke_pipeline()),
        ("CEREBRAS_BASE_URL", base_url),
    ];

    let mut record_env = shared.to_vec();
    record_env.push(("BURIN_SKIP_KEYCHAIN", "0".to_string()));
    record_env.push(("CEREBRAS_API_KEY", credential.to_string()));
    run("--llm-mock-record", &record_env);
    let observation = observations
        .try_recv()
        .expect("recording must reach the provider");
    assert!(observation.reached_chat_endpoint && observation.authorized);

    let body = std::fs::read_to_string(&fixture).expect("recording wrote a fixture");
    let lines: Vec<Value> = body
        .lines()
        .map(|line| serde_json::from_str(line).expect("fixture line is JSON"))
        .collect();
    assert_eq!(
        lines.first(),
        Some(&json!({"schemaVersion": 1, "strictScopes": false})),
        "a recording must start with the versioned header: {body}"
    );
    assert!(
        lines[1..].iter().any(|entry| entry["text"]
            .as_str()
            .is_some_and(|text| text.contains(PROVIDER_ANSWER))
            && entry["id"].is_string()
            && entry["scope"].is_string()),
        "every recorded response is a versioned entry: {body}"
    );

    // No key, and the provider is still listening: an answer here can only
    // come from the fixture.
    run("--llm-mock", &shared);
    assert!(
        observations.try_recv().is_err(),
        "a pure replay must never reach the provider"
    );
}

#[test]
fn a_replayed_prefix_hands_the_next_call_to_the_authenticated_provider() {
    let project = super::tempdir();
    let catalog = write_credential_smoke_provider_catalog(&project);
    let credential = "synthetic-live-tail-provider-credential";
    let (base_url, observations, _provider) = spawn_local_openai_provider(credential.to_string());
    let host_config = write_credential_smoke_host_config(&project, &base_url, true);
    let fixture = project.join("prefix.jsonl");
    std::fs::write(
        &fixture,
        concat!(
            "{\"schemaVersion\":1,\"strictScopes\":false,\"liveAfterCalls\":1}\n",
            "{\"id\":\"prefix\",\"scope\":\"default\",\"consume\":\"once\",",
            "\"match\":\"*\",\"text\":\"Recorded prefix reached.\"}\n",
        ),
    )
    .expect("write replay prefix");
    let pipeline = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/replay_then_live.harn");
    let (stdout, code) = run_headless_with_env(
        &project,
        &[
            "--print-json",
            "agent",
            "--model",
            "credential-smoke",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            &fixture.to_string_lossy(),
            "--task",
            "Replay the prefix, then finish with the live response.",
        ],
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            ("BURIN_PIPELINE", pipeline.to_string_lossy().into_owned()),
            ("BURIN_SKIP_KEYCHAIN", "0".to_string()),
            ("CEREBRAS_API_KEY", credential.to_string()),
            (
                "HARN_HOST_PROVIDERS_CONFIG",
                host_config.to_string_lossy().into_owned(),
            ),
            ("CEREBRAS_BASE_URL", base_url),
        ],
    );
    assert_eq!(code, 0, "live-tail run failed: {stdout}");
    let result = super::parse_stdout(&stdout);
    assert_eq!(result["completed"], json!(true), "{result}");
    assert!(
        result["assistant_text"]
            .as_str()
            .is_some_and(|text| text.contains(PROVIDER_ANSWER)),
        "the final response must come from the live provider: {result}"
    );
    let observation = observations
        .try_recv()
        .expect("the live call reached the provider");
    assert!(observation.reached_chat_endpoint && observation.authorized);
    assert!(
        observations.try_recv().is_err(),
        "only the tail reaches the provider"
    );
}
