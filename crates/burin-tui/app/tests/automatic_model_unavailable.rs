//! Automatic readiness refuses before provider access and preserves its typed cause.

#![cfg(unix)]

use serde_json::Value;

#[test]
fn no_eligible_hosted_or_installed_local_model_is_a_typed_refusal() {
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let mut catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    for variant in catalog["variants"].as_array_mut().unwrap() {
        variant["automatic_eligibility"] = Value::Null;
    }
    let canary = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let probe = std::net::TcpStream::connect(canary.local_addr().unwrap()).unwrap();
    let (accepted, _) = canary.accept().unwrap();
    canary.set_nonblocking(true).unwrap();
    drop((probe, accepted));
    let endpoint = format!("http://{}", canary.local_addr().unwrap());
    for provider in catalog["providers"].as_array_mut().unwrap() {
        provider["endpoint"]["base_url"] = if provider["classification"] == "local" {
            Value::String(String::new())
        } else {
            Value::String(endpoint.clone())
        };
        provider["endpoint"]["base_url_env"] = Value::Null;
    }
    let catalog_path = project.path().join("catalog.json");
    std::fs::write(&catalog_path, catalog.to_string()).unwrap();
    let credentials = "OPENAI_API_KEY=synthetic-readiness-key\n";
    std::fs::write(project.path().join(".env"), credentials).unwrap();
    let output = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
        .env_clear()
        .env("HOME", home.path())
        .env("BURIN_HOME", home.path().join(".burin"))
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1")
        .env("PATH", "/usr/bin:/bin")
        .env("BURIN_PROVIDER_CATALOG", &catalog_path)
        .env("OPENAI_API_KEY", "synthetic-readiness-key")
        .env("OPENAI_BASE_URL", &endpoint)
        .args(["headless", "--print-json", "agent", "--project"])
        .arg(project.path())
        .args(["--task", "Reply ready"])
        .output()
        .unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(output.status.code(), Some(1), "{value}");
    assert_eq!(value["reason"], "model_automatic_unavailable");
    assert_eq!(value["terminal_class"], "provider_misconfigured");
    assert_eq!(value["completed"], false);
    assert!(value["error"].as_str().unwrap().contains("--model"));
    let combined = format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!combined.contains("synthetic-readiness-key"));
    assert!(value.get("resolved").is_none());
    assert_eq!(
        canary.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock,
        "readiness must not silently switch to the keyed hosted route"
    );
    assert_eq!(
        std::fs::read_to_string(project.path().join(".env")).unwrap(),
        credentials
    );
}
