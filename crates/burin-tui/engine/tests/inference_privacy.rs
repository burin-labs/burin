//! Consent must reach provider admission through both shared engine modes.
//! The native and Rust probes share one counting provider fixture.

use std::path::{Path, PathBuf};
use std::time::Duration;

use burin_tui_engine::{ChannelTransport, EngineConfig, EngineInteractivity};
use serde_json::json;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

struct ProviderProbe {
    child: Child,
    endpoint: String,
    receipt: PathBuf,
}

impl ProviderProbe {
    async fn start(root: &Path) -> Self {
        let receipt = root.join("requests.json");
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Tests/Fixtures/privacy-model-server.py");
        let mut child = Command::new(if cfg!(windows) { "python" } else { "python3" })
            .arg(fixture)
            .arg(&receipt)
            .arg(std::process::id().to_string())
            .stdout(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start the shared provider fixture");
        let mut endpoint = String::new();
        tokio::time::timeout(
            Duration::from_secs(30),
            BufReader::new(child.stdout.take().unwrap()).read_line(&mut endpoint),
        )
        .await
        .expect("provider fixture startup deadline")
        .expect("read the listening endpoint");
        let endpoint = endpoint.trim().to_string();
        assert!(endpoint.starts_with("http://127.0.0.1:"));
        Self {
            child,
            endpoint,
            receipt,
        }
    }

    fn requests(&self) -> Vec<String> {
        serde_json::from_slice(&std::fs::read(&self.receipt).unwrap()).unwrap()
    }
}

fn probe_source(provider: &str) -> String {
    format!(
        r#"
fn main(harness: Harness) {{
  const outcome = try {{
    const response = harness.llm.call("privacy transport probe", nil, {{
      provider: "{provider}", model: "llama-3.3-70b-versatile",
      max_tokens: 16, retries: 0, stream: false,
    }},)
    {{allowed: true, text: response.text}}
  }} catch (error) {{
    {{allowed: false, error: to_string(error)}}
  }}
  harness.runtime.emit_response({{text: json_stringify(outcome)}})
}}
"#
    )
}

#[tokio::test]
async fn both_engine_modes_enforce_consent_before_provider_transport() {
    let env = common::EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_CODE_INDEX_SESSION_WARM",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_PROVIDERS_CONFIG",
        "HARN_LLM_CALLS_DISABLED",
        "HARN_INFERENCE_BOUNDARY_JSON",
        "GROQ_API_KEY",
        "GROQ_BASE_URL",
        "LOCAL_LLM_BASE_URL",
    ]);
    let project = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.json");
    let mut probe = ProviderProbe::start(&root).await;
    let providers = root.join("providers.toml");
    std::fs::write(&providers, format!(
        "[providers.groq]\nbase_url = \"{0}/v1\"\nauth_style = \"none\"\n[providers.local]\nbase_url = \"{0}\"\nauth_style = \"none\"\n", probe.endpoint
    )).unwrap();
    let dotenv = root.join("empty.env");
    std::fs::write(&dotenv, "").unwrap();
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_EVAL_ENV_FILE", &dotenv);
    env.set("BURIN_CODE_INDEX_SESSION_WARM", "0");
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("HARN_STATE_DIR", root.join(".harn"));
    env.set("HARN_PROJECT_ROOT", &root);
    env.set("HARN_HOST_PROVIDERS_CONFIG", &providers);
    env.set("GROQ_API_KEY", "synthetic-privacy-probe");
    env.set("GROQ_BASE_URL", format!("{}/v1", probe.endpoint));
    env.set("LOCAL_LLM_BASE_URL", &probe.endpoint);
    // An ambient/project value cannot widen the machine's missing-consent floor.
    env.set(
        "HARN_INFERENCE_BOUNDARY_JSON",
        r#"{"reach":"any_hosted","allow_training_discounts":true}"#,
    );
    for interactivity in [
        EngineInteractivity::Interactive,
        EngineInteractivity::NonInteractive,
    ] {
        for (profile, provider, allowed) in [
            (
                json!({"inferenceReach":"anyHosted","allowTrainingDiscounts":true}),
                "groq",
                true,
            ),
            (serde_json::Value::Null, "groq", false),
            (
                json!({"inferenceReach":"localOnly","allowTrainingDiscounts":false}),
                "groq",
                false,
            ),
            (
                json!({"inferenceReach":"localOnly","allowTrainingDiscounts":true}),
                "groq",
                false,
            ),
            (serde_json::Value::Null, "local", true),
        ] {
            let stored = if profile.is_null() {
                json!({})
            } else {
                json!({"privacy":profile})
            };
            std::fs::write(&config, serde_json::to_vec(&stored).unwrap()).unwrap();
            let before = probe.requests().len();
            let (result, _) = common::run_engine_probe_with_config(
                root.to_str().unwrap(),
                &probe_source(provider),
                "verify inference consent",
                Duration::from_secs(30),
                EngineConfig {
                    interactivity,
                    ..EngineConfig::default().without_provider_credentials()
                },
            )
            .await;
            assert_eq!(
                result["allowed"],
                json!(allowed),
                "{provider}: {stored}: {result}"
            );
            let requests = probe.requests();
            if allowed {
                assert_eq!(&requests[before..], &["/v1/chat/completions"]);
                assert_eq!(result["text"], "privacy transport fired");
            } else {
                assert_eq!(
                    requests.len(),
                    before,
                    "forbidden inference reached transport"
                );
                assert!(result["error"]
                    .as_str()
                    .unwrap()
                    .contains("inference_boundary.local_only"));
            }
        }
        let before = probe.requests().len();
        std::fs::write(
            &config,
            r#"{"privacy":{"inferenceReach":"secret-canary","allowTrainingDiscounts":false}}"#,
        )
        .unwrap();
        let error = match ChannelTransport::spawn_with_config(
            None,
            EngineConfig {
                interactivity,
                ..EngineConfig::default().without_provider_credentials()
            },
        ) {
            Err(error) => error,
            Ok(_) => panic!("malformed consent must refuse engine startup"),
        };
        assert!(!format!("{error:#}").contains("secret-canary"));
        assert_eq!(probe.requests().len(), before);
    }
    probe.child.kill().await.expect("settle provider fixture");
}
