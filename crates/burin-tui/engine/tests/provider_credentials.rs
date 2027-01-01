//! The ACP startup path must install the combined session and durable provider.
//! Reading the memory grant falsifies a missing runtime-configurator injection;
//! reading the file grant falsifies a memory-only startup provider.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::time::Duration;

use burin_tui_engine::{EngineConfig, EngineInteractivity, ProviderCredentialMode};
use harn_vm::secrets::{FileSecretProvider, SecretBytes, SecretId, SecretProvider};

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::EnvGuard;

const PROBE: &str = r#"
fn main(harness: Harness) {
  const memory = harness.secrets.read("harn-secret://burin.provider_auth/openai_api_key")
  const durable = harness.secrets.read("harn-secret://burin.provider_auth/saved_grant")
  const result = json_stringify({
    memory_matches: memory == "synthetic-session-grant",
    durable_matches: durable == "synthetic-durable-grant",
  })
  harness.runtime.emit_response({text: result})
  return result
}
"#;

#[tokio::test]
async fn acp_startup_installs_memory_and_file_grants_in_both_launch_modes() {
    let env = EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_KEYCHAIN",
        "BURIN_HARN_SECRET_STORE_PATH",
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_CODE_INDEX_SESSION_WARM",
        "HARN_SECRET_PROVIDERS",
        "HARN_SECRET_FILE_PATH",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_LLM_CALLS_DISABLED",
        "OPENAI_API_KEY",
    ]);
    let project = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.join("secrets.json");
    let dotenv = root.join("empty.env");
    std::fs::write(&dotenv, "").unwrap();
    env.set("BURIN_HARN_SECRET_STORE_PATH", &path);
    env.set("BURIN_CREDENTIAL_STORE_PATH", root.join("credentials.json"));
    env.set("BURIN_EVAL_ENV_FILE", &dotenv);
    env.set("BURIN_CODE_INDEX_SESSION_WARM", "0");
    env.set("HARN_STATE_DIR", root.join(".harn"));
    env.set("HARN_PROJECT_ROOT", &root);
    env.set("HARN_LLM_CALLS_DISABLED", "1");
    let file = FileSecretProvider::new(&path).unwrap();
    file.put(
        &SecretId::new("burin.provider_auth", "saved_grant"),
        SecretBytes::from("synthetic-durable-grant"),
    )
    .await
    .unwrap();

    for interactivity in [
        EngineInteractivity::Interactive,
        EngineInteractivity::NonInteractive,
    ] {
        env.set("HARN_SECRET_PROVIDERS", "file");
        env.set("OPENAI_API_KEY", "synthetic-session-grant");
        let config = EngineConfig {
            provider_credentials: ProviderCredentialMode::Brokered,
            interactivity,
            ..EngineConfig::default()
        };
        let (result, _) = common::run_engine_probe_with_config(
            root.to_str().unwrap(),
            PROBE,
            "verify credential startup without a provider request",
            Duration::from_secs(60),
            config,
        )
        .await;
        assert_eq!(
            result,
            serde_json::json!({"memory_matches": true, "durable_matches": true})
        );
    }
}
