//! Published-runtime connector recovery, exercised by the Harn-linked app gate.

use burin_tui_host::{BurinHostResponder, HostConfig};
use burin_tui_protocol::{HostResponder, HostResponse};
use burin_tui_util::test_env::EnvGuard;
use serde_json::{json, Value};
use tempfile::TempDir;

fn host_call(responder: &BurinHostResponder, name: &str, args: Value) -> Value {
    match responder.respond("host/call", &json!({"name": name, "args": args})) {
        HostResponse::Ok(value) => value,
        HostResponse::Err { message, .. } => panic!("{message}"),
    }
}

#[test]
fn explicit_private_store_status_republishes_service_operations_next_turn() {
    use std::process::Command;
    let root = TempDir::new().unwrap();
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_HARN_BINARY",
        "HARN_SECRET_PROVIDERS",
        "HARN_SECRET_FILE_PATH",
    ]);
    env.set("BURIN_HOME", root.path());
    std::fs::write(
        root.path().join("harn.toml"),
        r#"
[package]
name = "explicit-service-recovery"
[[providers]]
id = "fixture"
connector = { harn = "./connector.harn" }
[providers.setup]
auth_type = "api-key"
flow = "cli"
required_secrets = [{ id = "fixture/token", direction = "outbound" }]
[providers.service]
name = "Fixture service"
description = "Local recovery fixture"
[[providers.service.operations]]
id = "list"
capability = "list"
purpose = "Read fixture entries"
kind = "modeled_action"
effect = "read"
environments = ["test"]
"#,
    )
    .unwrap();
    std::fs::write(
        root.path().join("connector.harn"),
        "pipeline default(harness: Harness) { return \"local-only\" }\n",
    )
    .unwrap();
    let binary = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/bin/harn")
        .canonicalize()
        .unwrap();
    let store = root.path().join("private-store").join("credentials.json");
    let input = root.path().join("private-input.txt");
    std::fs::write(&input, "synthetic-local-recovery-only").unwrap();
    let invoke = |args: &[&str], chain: &str| {
        Command::new(&binary)
            .current_dir(root.path())
            .args(args)
            .env("HARN_SECRET_PROVIDERS", chain)
            .env("HARN_SECRET_FILE_PATH", &store)
            .output()
            .unwrap()
    };
    let written = invoke(
        &[
            "connect",
            "api-key",
            "--connector",
            "fixture",
            "--secret-id",
            "fixture/token",
            "--value-file",
            input.to_str().unwrap(),
            "--json",
        ],
        "file",
    );
    assert!(
        written.status.success(),
        "{}",
        String::from_utf8_lossy(&written.stderr)
    );
    let explicit = invoke(&["connect", "status", "--json"], "file");
    assert!(
        explicit.status.success(),
        "{}",
        String::from_utf8_lossy(&explicit.stderr)
    );
    let value: Value = serde_json::from_slice(&explicit.stdout).unwrap();
    let report = burin_tui_util::connectors::parse_status(&value).unwrap();
    assert_eq!(report.connectors.len(), 1);
    assert!(report.connectors[0].usable, "{report:?}");
    let automatic = invoke(&["connect", "status", "--json"], "env");
    let automatic: Value = serde_json::from_slice(&automatic.stdout).unwrap();
    assert_eq!(automatic["data"]["connectors"][0]["usable"], false);
    env.set("BURIN_HARN_BINARY", &binary);
    env.set("HARN_SECRET_PROVIDERS", "file");
    env.set("HARN_SECRET_FILE_PATH", &store);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    let config = HostConfig::default().with_connected_services(root.path().to_str().unwrap());
    let responder = BurinHostResponder::with_config(root.path(), config);
    let startup = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(startup["connected_services"]["services"], json!({}));
    assert_eq!(
        startup["connected_services"]["unavailable"][0]["status"],
        "unknown"
    );
    responder
        .session_controls()
        .set_connected_service_report(&report);
    let next = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(next["connected_services"]["enabled"], json!(["fixture"]));
    assert_eq!(
        next["connected_services"]["services"]["fixture"]["operations"][0]["id"],
        "list"
    );
    assert_eq!(next["connected_services"]["unavailable"], json!([]));
    std::fs::write(
        root.path().join("projection.json"),
        serde_json::to_vec(&next).unwrap(),
    )
    .unwrap();
    let pipelines = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/pipelines")
        .canonicalize()
        .unwrap();
    let projection = format!(
        r#"
import {{ projected_connector_services }} from "{}/lib/integrations/connector-manifest"
import {{ projected_connector_description }} from "{}/lib/integrations/connector-tools"
pipeline test_explicit_service_projection(harness: Harness) {{
  const input = json_parse(harness.fs.read_text("projection.json"))
  const services = projected_connector_services(input)
  assert(len(services) == 1)
  assert(services[0]?.provider == "fixture")
  const description = projected_connector_description(services)
  assert(description.contains("list:"))
  assert(description.contains("Read fixture entries"))
  harness.stdio.print("explicit-service-tool-projection-reached")
}}
"#,
        pipelines.display(),
        pipelines.display()
    );
    std::fs::write(root.path().join("projection.harn"), projection).unwrap();
    let installed = invoke(&["install"], "env");
    assert!(
        installed.status.success(),
        "{}",
        String::from_utf8_lossy(&installed.stderr)
    );
    // The canonical projection imports Burin's pinned connector modules.
    // Reuse that exact lock rather than the fixture's connector-only lock.
    std::fs::copy(
        pipelines.join("../../../../harn.lock"),
        root.path().join("harn.lock"),
    )
    .unwrap();
    // Projection consumes the issued report, not the connector's trigger API.
    // The status-only fixture does not implement a runnable connector.
    std::fs::write(
        root.path().join("harn.toml"),
        "[package]\nname = \"explicit-service-projection\"\n",
    )
    .unwrap();
    let projected = invoke(
        &[
            "test",
            "--trusted-host-dispatch",
            "--fail-on-skip",
            "--verbose",
            "projection.harn",
        ],
        "env",
    );
    assert!(
        projected.status.success(),
        "{}{}",
        String::from_utf8_lossy(&projected.stdout),
        String::from_utf8_lossy(&projected.stderr)
    );
    // Harn 0.10.192 moved a case's own output from stdout to stderr.
    let output = [projected.stdout.as_slice(), projected.stderr.as_slice()].concat();
    assert!(String::from_utf8_lossy(&output).contains("explicit-service-tool-projection-reached"));
    burin_tui_util::connected_services::set_enabled(
        burin_tui_util::connected_services::ConnectedService::parse("fixture").unwrap(),
        false,
    )
    .unwrap();
    std::fs::write(root.path().join("harn.toml"), "[package\n").unwrap();
    assert!(burin_tui_util::connectors::fetch_status(
        root.path().to_str().unwrap(),
        burin_tui_util::connectors::StatusPurpose::Explicit
    )
    .is_err());
    std::fs::write(
        root.path().join("harn.toml"),
        "[package]\nname = \"explicit-service-projection\"\n",
    )
    .unwrap();
    let disabled = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(disabled["connected_services"]["enabled"], json!([]));
    assert_eq!(
        disabled["connected_services"]["services"],
        next["connected_services"]["services"]
    );
    std::fs::write(
        root.path().join("projection.json"),
        serde_json::to_vec(&disabled).unwrap(),
    )
    .unwrap();
    std::fs::write(
        root.path().join("disabled-projection.harn"),
        format!(
            r#"
import {{ projected_connector_services }} from "{}/lib/integrations/connector-manifest"
import {{ projected_connector_description }} from "{}/lib/integrations/connector-tools"
pipeline test_disabled_service_projection(harness: Harness) {{
  const services = projected_connector_services(json_parse(harness.fs.read_text("projection.json")))
  assert(len(services) == 0)
  const description = projected_connector_description(services)
  assert(!description.contains("list:"))
  assert(description.contains("No connected service currently offers operations"))
  harness.stdio.print("disabled-service-zero-tools-reached")
}}
"#,
            pipelines.display(),
            pipelines.display()
        ),
    )
    .unwrap();
    let refused = invoke(
        &[
            "test",
            "--trusted-host-dispatch",
            "--fail-on-skip",
            "--verbose",
            "disabled-projection.harn",
        ],
        "env",
    );
    assert!(
        refused.status.success(),
        "{}{}",
        String::from_utf8_lossy(&refused.stdout),
        String::from_utf8_lossy(&refused.stderr)
    );
    let output = [refused.stdout.as_slice(), refused.stderr.as_slice()].concat();
    assert!(String::from_utf8_lossy(&output).contains("disabled-service-zero-tools-reached"));
}
