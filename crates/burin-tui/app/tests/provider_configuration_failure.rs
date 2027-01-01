//! Provider preparation errors keep typed cause and exclude endpoint credentials.

use serde_json::Value;

mod common;

#[cfg(unix)]
fn catalog_without_automatic_routes() -> Value {
    let source_catalog = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json");
    let mut fixture: Value =
        serde_json::from_slice(&std::fs::read(source_catalog).unwrap()).unwrap();
    for variant in fixture["variants"].as_array_mut().unwrap() {
        variant["automatic_eligibility"] = Value::Null;
    }
    for provider in fixture["providers"].as_array_mut().unwrap() {
        if provider["classification"] == "local" {
            provider["endpoint"]["base_url"] = Value::String("http://127.0.0.1:1".into());
            provider["endpoint"]["base_url_env"] = Value::String("LOCAL_LLM_BASE_URL".into());
        }
    }
    fixture
}

#[cfg(unix)]
fn run_readiness_case(
    root: &std::path::Path,
    catalog: &std::path::Path,
    selector: Option<&str>,
) -> std::process::Output {
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .env_clear()
        .env("HOME", root)
        .env("BURIN_HOME", root.join(".burin"))
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1")
        .env("PATH", "/usr/bin:/bin")
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("LOCAL_LLM_BASE_URL", "http://127.0.0.1:1")
        .env("OPENAI_API_KEY", "sk-test-readiness-not-a-real-key")
        .env("OPENAI_BASE_URL", "http://127.0.0.1:1")
        .args(["headless", "--print-json", "agent", "--project"])
        .arg(root)
        .args(["--task", "Reply ready"]);
    if let Some(selector) = selector {
        command.args(["--model", selector]);
    }
    command.output().unwrap()
}

#[test]
#[cfg(unix)]
fn unavailable_automatic_default_names_the_keyed_alternative_without_switching() {
    let root = tempfile::tempdir().unwrap();
    let mut fixture = catalog_without_automatic_routes();
    let default = fixture["variants"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|variant| variant["id"] == "high-reasoning" && variant["provider"] == "anthropic")
        .expect("fixture needs a hosted Anthropic route");
    let default_model = default["model_id"].as_str().unwrap().to_owned();
    default["automatic_eligibility"] = serde_json::json!({
        "schema": "harn.automatic_model_eligibility.v1",
        "decision": "eligible",
        "receipts": [
            {"kind": "tool_call_fidelity", "source": "synthetic-test-only", "observed_at": "2026-01-01", "harn_version": "test", "passed": 1, "trials": 1},
            {"kind": "provider_health", "source": "synthetic-test-only", "observed_at": "2026-01-01", "harn_version": "test", "passed": 1, "trials": 1}
        ]
    });
    let fixture_json = fixture.to_string();
    let alternative = burin_tui_util::model_catalog::ProviderCatalog::from_json_str(&fixture_json)
        .unwrap()
        .default_model_for_provider("openai")
        .expect("fixture needs a keyed OpenAI alternative");
    let catalog = root.path().join("fixture-provider-catalog.json");
    std::fs::write(&catalog, fixture_json).unwrap();
    let run = |selector: Option<&str>| {
        let output = run_readiness_case(root.path(), &catalog, selector);
        let value: Value = serde_json::from_slice(&output.stdout).expect("structured refusal");
        (output.status.code(), value)
    };
    let (code, automatic) = run(None);
    assert_eq!(code, Some(1), "{automatic}");
    assert_eq!(automatic["terminal_class"], "provider_misconfigured");
    let message = automatic["error"].as_str().unwrap();
    assert_eq!(message.matches("provider 'anthropic' requires").count(), 1);
    assert!(
        message.contains(&format!("openai/{}", alternative.model_id)),
        "{message}"
    );
    assert!(
        message.contains(&format!("--model 'openai:{}'", alternative.model_id)),
        "{message}"
    );
    assert!(message.contains("privacy choice"), "{message}");
    let (_, explicit) = run(Some(&format!("anthropic:{default_model}")));
    assert_eq!(explicit["terminal_class"], "provider_misconfigured");
    assert!(!explicit["error"]
        .as_str()
        .unwrap()
        .contains("A provider key is available"));
    std::fs::create_dir_all(root.path().join(".burin")).unwrap();
    std::fs::write(
        root.path().join(".burin/config.json"),
        r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false}}"#,
    )
    .unwrap();
    let (code, hosted) = run(None);
    assert_eq!(code, Some(1), "{hosted}");
    assert!(hosted["error"]
        .as_str()
        .unwrap()
        .contains(&format!("openai/{}", alternative.model_id)));
}

#[test]
#[cfg(unix)]
fn no_automatic_model_is_a_typed_configuration_refusal() {
    let root = tempfile::tempdir().unwrap();
    let catalog = root.path().join("fixture-provider-catalog.json");
    std::fs::write(&catalog, catalog_without_automatic_routes().to_string()).unwrap();
    let output = run_readiness_case(root.path(), &catalog, None);
    let value: Value = serde_json::from_slice(&output.stdout).expect("structured refusal");
    assert_eq!(output.status.code(), Some(1), "{value}");
    assert_eq!(value["terminal_class"], "provider_misconfigured", "{value}");
    assert_eq!(value["reason"], "model_automatic_unavailable", "{value}");
    assert!(value["error"]
        .as_str()
        .unwrap()
        .contains("Choose a model with --model"));
    assert!(!String::from_utf8_lossy(&output.stdout).contains("sk-test-readiness-not-a-real-key"));
    let unknown = run_readiness_case(
        root.path(),
        &catalog,
        Some("unknown-model-alias-for-readiness-test"),
    );
    let unknown_value: Value = serde_json::from_slice(&unknown.stdout).unwrap();
    assert_eq!(unknown.status.code(), Some(1), "{unknown_value}");
    assert_eq!(unknown_value["reason"], "model_selector_unresolved");
    assert_ne!(unknown_value["terminal_class"], "provider_misconfigured");
}

#[test]
fn malformed_provider_endpoint_is_configuration_without_exposing_its_value() {
    let project = tempfile::tempdir().unwrap();
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--task",
            "Reply ready.",
        ],
        None,
        &[
            (
                "GROQ_BASE_URL",
                "https://synthetic-user:synthetic-secret@[invalid".into(),
            ),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
        ],
    );
    let result: Value = serde_json::from_str(&stdout).expect("structured startup failure");
    assert_ne!(code, 0, "{stdout}");
    assert_eq!(result["completed"], false);
    assert_eq!(result["terminal_class"], "provider_misconfigured");
    assert_eq!(
        result["configuration_error"],
        serde_json::json!({
            "kind": "invalid_endpoint", "provider": "groq"
        })
    );
    assert!(!stdout.contains("synthetic-secret"));
}

#[test]
fn malformed_project_endpoint_uses_the_launchers_dotenv_precedence() {
    let project = tempfile::tempdir().unwrap();
    std::fs::write(
        project.path().join(".env"),
        "GROQ_BASE_URL=https://synthetic-user:synthetic-secret@[invalid\n",
    )
    .unwrap();
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--task",
            "Reply ready.",
        ],
        None,
        &[
            ("GROQ_BASE_URL", String::new()),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
        ],
    );
    let result: Value = serde_json::from_str(&stdout).expect("structured startup failure");
    assert_ne!(code, 0);
    assert_eq!(result["terminal_class"], "provider_misconfigured");
    assert_eq!(
        result["configuration_error"],
        serde_json::json!({"kind": "invalid_endpoint", "provider": "groq"})
    );
    assert!(!stdout.contains("synthetic-secret"));

    let (resolve_stdout, resolve_code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "resolve-model",
            "--model",
            "groq/openai/gpt-oss-120b",
        ],
        None,
        &[("GROQ_BASE_URL", String::new())],
    );
    let resolve: Value = serde_json::from_str(&resolve_stdout).expect("structured route failure");
    assert_ne!(resolve_code, 0);
    assert_eq!(resolve["terminal_class"], "provider_misconfigured");
    assert_eq!(resolve["configuration_error"]["kind"], "invalid_endpoint");
    assert!(!resolve_stdout.contains("synthetic-secret"));

    let (override_stdout, override_code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "resolve-model",
            "--model",
            "groq/openai/gpt-oss-120b",
        ],
        None,
        &[("GROQ_BASE_URL", "http://127.0.0.1:9".into())],
    );
    let overridden: Value =
        serde_json::from_str(&override_stdout).expect("structured route refusal");
    assert!(
        (override_code == 0 && overridden["ok"] == true)
            || (override_code != 0 && overridden["reason"] == "privacy_refused")
    );
    assert_ne!(overridden["terminal_class"], "provider_misconfigured");
    assert!(!override_stdout.contains("synthetic-secret"));
}
