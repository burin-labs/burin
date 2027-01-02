mod common;
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use serde_json::Value;
use std::io::BufRead;

fn run(invalid_classifier: bool, model: &str, effort: Option<&str>) -> (Value, Vec<Value>) {
    run_with_usage(
        invalid_classifier,
        model,
        effort,
        reasoning_provider::REPORTED_TOKENS,
    )
}

fn run_with_usage(
    invalid_classifier: bool,
    model: &str,
    effort: Option<&str>,
    tokens: Option<(usize, usize)>,
) -> (Value, Vec<Value>) {
    let _provider_environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start_with_usage(false, tokens);
    provider.set_invalid_classifier(invalid_classifier);
    let project = tempfile::tempdir().unwrap();
    let host_config = provider
        .host_config(project.path())
        .to_string_lossy()
        .into_owned();
    let mut arguments = vec![
        "--print-json",
        "agent",
        "--model",
        model,
        "--approve",
        "auto",
        "--trust-workspace",
        "--no-web",
        "--needs-link",
        "false",
        "--timeout",
        common::AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--task",
        "Reply with the single word ready. Do not use tools.",
    ];
    if let Some(effort) = effort {
        arguments.extend(["--effort", effort]);
    }
    let mut stderr_reader = None;
    let (stdout, code) = common::run_headless_with_env_and_control(
        project.path(),
        &arguments,
        None,
        &[
            ("GROQ_BASE_URL", format!("{}/groq/v1", provider.root())),
            ("GEMINI_BASE_URL", provider.root()),
            ("HARN_HOST_PROVIDERS_CONFIG", host_config.clone()),
            ("HARN_PROVIDERS_CONFIG", host_config),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
            ("GEMINI_API_KEY", "synthetic-loopback-fixture".into()),
            ("BURIN_CACHE_DISABLE", "1".into()),
            ("BURIN_LOCALE", "en".into()),
        ],
        |child| {
            let stderr = child.stderr.take().expect("headless stderr pipe");
            stderr_reader = Some(std::thread::spawn(move || {
                std::io::BufReader::new(stderr)
                    .lines()
                    .collect::<Result<Vec<_>, _>>()
                    .expect("read live headless stderr")
            }));
        },
    );
    let stderr = stderr_reader.unwrap().join().unwrap();
    let output: Value = serde_json::from_str(&stdout).expect("real headless JSON envelope");
    assert_eq!(code, 0, "headless completion: {}", output["error"]);
    let record_path = output["conversation_artifacts"]["run_record"]
        .as_str()
        .unwrap();
    let record: Value = serde_json::from_slice(&std::fs::read(record_path).unwrap()).unwrap();
    let requests = provider.requests();
    let spend: Vec<_> = stderr
        .iter()
        .filter(|line| line.starts_with("burin: cost: "))
        .collect();
    assert_eq!(
        spend.len(),
        requests.len(),
        "one line per settled call: {stderr:?}"
    );
    for (index, line) in spend.iter().enumerate() {
        let calls = index + 1;
        assert!(line.ends_with(&format!("model calls: {calls}")), "{line}");
        match tokens {
            None => {
                assert!(
                    line.contains("unpriced"),
                    "missing usage must stay unknown: {line}"
                );
                assert!(!line.contains("cost: $0.0000"), "{line}");
            }
            Some((0, 0)) => {
                assert!(line.contains("cost: $0.0000"), "measured zero: {line}");
                assert!(!line.contains("unpriced"), "{line}");
            }
            _ => {}
        }
    }
    let calls = output["reasoning_effort"]["calls"]
        .as_array()
        .expect("measured receipts");
    assert!(
        requests.len() >= 2,
        "classification and actor must actually run"
    );
    reasoning_provider::assert_receipts(calls, &requests);
    assert_eq!(
        output["reasoning_effort"]["calls"],
        record["evidence"]["reasoning_receipts"]
    );
    assert!(output["reasoning_effort"]["gaps"]
        .as_array()
        .unwrap()
        .is_empty());
    for role in ["burin.classify.task_intent", "agent.main"] {
        assert!(
            calls.iter().any(|call| call["call_role"] == role),
            "missing {role}: {calls:?}"
        );
    }
    assert!(calls
        .iter()
        .all(|call| call["call_role"] != "completion.judge"));
    assert_eq!(
        output["completion_receipt"]["stop_decision"]["accepted"],
        true
    );
    if tokens == reasoning_provider::REPORTED_TOKENS {
        reasoning_provider::assert_usage(&record, requests.len());
    }
    assert_eq!(
        output["usage"]["cost_and_token_coverage"],
        "iteration_events_only"
    );
    (output, requests)
}

#[test]
fn first_call_without_usage_is_visible_and_never_reported_as_free() {
    run_with_usage(false, "groq/openai/gpt-oss-120b", None, None);
}

#[test]
fn first_call_with_measured_zero_usage_is_visible_as_zero() {
    run_with_usage(false, "groq/openai/gpt-oss-120b", None, Some((0, 0)));
}

#[test]
fn default_effort_records_preparation_and_names_the_default() {
    let ambient = burin_tui_util::test_env::EnvGuard::new(&reasoning_provider::RESOURCE_SELECTORS);
    let unrelated_resources = tempfile::tempdir().unwrap();
    for selector in reasoning_provider::RESOURCE_SELECTORS {
        ambient.set(selector, unrelated_resources.path().join("absent-resource"));
    }
    let (output, requests) = run(false, "groq/openai/gpt-oss-120b", None);
    assert_eq!(
        requests.len(),
        2,
        "a valid classifier answer needs one request"
    );
    assert_eq!(
        output["reasoning_effort"]["requested"]["source"],
        "model_default"
    );
    assert!(output["reasoning_effort"]["requested"]["level"].is_null());
    let actor = output["reasoning_effort"]["calls"]
        .as_array()
        .unwrap()
        .iter()
        .find(|call| call["call_role"] == "agent.main")
        .unwrap();
    assert!(
        actor["resolved_level"].is_string(),
        "the model default is measured"
    );
}

#[test]
fn fixture_endpoint_facts_do_not_widen_privacy_or_follow_another_endpoint() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start(false);
    for (reach, change_endpoint, rule) in [
        ("localOnly", false, "inference_boundary.local_only"),
        (
            "anyHosted",
            true,
            "inference_boundary.endpoint_unrecognized",
        ),
    ] {
        for (model, endpoint_key) in [
            ("groq/openai/gpt-oss-120b", "GROQ_BASE_URL"),
            ("gemini/gemini-3.6-flash", "GEMINI_BASE_URL"),
        ] {
            let project = tempfile::tempdir().unwrap();
            let host_config = provider
                .host_config(project.path())
                .to_string_lossy()
                .into_owned();
            let home = common::provision_hermetic_burin_home(project.path());
            std::fs::write(
                home.join("config.json"),
                serde_json::json!({
                    "privacy": {"inferenceReach": reach, "allowTrainingDiscounts": true}
                })
                .to_string(),
            )
            .unwrap();
            let mut env = vec![
                ("HARN_HOST_PROVIDERS_CONFIG", host_config.clone()),
                ("HARN_PROVIDERS_CONFIG", host_config),
            ];
            if change_endpoint {
                env.push((endpoint_key, format!("{}/unverified", provider.root())));
            }
            let (stdout, code) = common::run_headless_with_env(
                project.path(),
                &["resolve-model", "--model", model],
                None,
                &env,
            );
            let result: Value = serde_json::from_str(&stdout).unwrap();
            assert_eq!(code, 1, "{result}");
            assert_eq!(result["governing_rule"], rule, "{result}");
            assert!(provider.requests().is_empty(), "refused route reached HTTP");
        }
    }
}

#[test]
fn failed_classifier_retries_and_repair_survive_persistence_and_xhigh_lowering_stays_visible() {
    let (output, requests) = run(true, "gemini/gemini-3.6-flash", Some("xhigh"));
    assert!(
        requests.len() == 4,
        "invalid classification must reach its schema retry and repair before the actor"
    );
    assert!(
        output["logs"]
            .to_string()
            .contains("TASK_INTENT_CLASSIFIER_FAIL"),
        "the exhausted classifier must take its real fallback path: {output}"
    );
    assert_eq!(
        output["reasoning_effort"]["calls"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|call| call["call_role"] == "burin.classify.task_intent")
            .count(),
        3
    );
    assert_eq!(output["reasoning_effort"]["requested"]["level"], "xhigh");
    assert_eq!(
        output["reasoning_effort"]["requested"]["source"],
        "command_line"
    );
    let actor = output["reasoning_effort"]["calls"]
        .as_array()
        .unwrap()
        .iter()
        .find(|call| call["call_role"] == "agent.main")
        .unwrap();
    assert_eq!(actor["resolved_level"], "xhigh");
    assert_eq!(actor["sent_value"], "high");
}
