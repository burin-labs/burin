//! CRITICAL probe: prove the in-process agent-loop FS sandbox can READ the
//! per-run feature-flag overlay at the path the meter harness pins.
//!
//! This is the #1 risk of the flag-injection foundation. The Harn read client
//! (`lib/host/feature-flags.harn`) reads the overlay via `harness.fs.read_text`,
//! which is governed by the engine's ACP filesystem sandbox — NOT by the
//! unsandboxed `harn test` VM. So a `harn test` unit pass does NOT prove the
//! overlay is actually reachable in the real agent loop: a path outside a
//! registered sandbox root degrades to "" -> ALL-OFF *silently*, which would
//! make every flag arm secretly identical to baseline.
//!
//! These tests drive the REAL in-process engine (`ChannelTransport`) with a tiny
//! pipeline that reads `BURIN_FLAGS_LOCAL_FILE` through `harness.fs.read_text` —
//! the exact builtin the flag client uses — and emits whether the known flag was
//! seen.
//!
//!   1. Overlay under the project's `.burin/` (a registered WORKSPACE root):
//!      the flag MUST be seen (sandbox-reachable, not silently OFF).
//!   2. Overlay at a sandbox-BLOCKED path (`/etc/...`, not a registered root):
//!      the read MUST degrade to ALL-OFF gracefully — no crash, no engine error.

use std::time::Duration;

use burin_tui_engine::BURIN_SANDBOX_CONFIG_ENV;
use serde_json::Value;
use tokio::sync::Mutex;

mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::{run_engine_probe, EnvGuard};

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const HARN_ENV_VARS: [&str; 4] = [
    "HARN_PROJECT_ROOT",
    "HARN_STATE_DIR",
    "BURIN_FLAGS_LOCAL_FILE",
    BURIN_SANDBOX_CONFIG_ENV,
];

/// A self-contained probe pipeline that mirrors the flag client's read path:
/// read `BURIN_FLAGS_LOCAL_FILE` via `harness.fs.read_text` (the exact builtin
/// `host_read_text` wraps), parse the flat overlay, and emit the resolved
/// `<key>` variant. A blocked/missing read degrades to "" -> all-OFF, exactly
/// as the production client does.
const PROBE_PIPELINE: &str = r#"
fn main(harness: Harness) {
  let path = harness.env.get("BURIN_FLAGS_LOCAL_FILE") ?? ""
  let raw = try {
    harness.fs.read_text(path)
  } catch {
    ""
  }
  let parsed = if raw == "" {
    {}
  } else {
    try {
      json_parse(raw)
    } catch {
      nil
    }
  }
  let overlay = if type_of(parsed) == "dict" {
    parsed
  } else {
    {}
  }
  let value = overlay["probe.flag"]
  let variant = if type_of(value) == "bool" {
    if value {
      "on"
    } else {
      "off"
    }
  } else if type_of(value) == "string" {
    value
  } else {
    "off"
  }
  let envelope = json_stringify({read_ok: raw != "", variant: variant})
  harness.runtime.emit_response({text: envelope})
  return envelope
}
"#;

/// Run the probe pipeline against the real engine with a given overlay path, and
/// return the emitted `{ read_ok, variant }` envelope.
async fn run_probe(project_root: &str, overlay_path: &str) -> Value {
    std::env::set_var("HARN_PROJECT_ROOT", project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));
    std::env::set_var("BURIN_FLAGS_LOCAL_FILE", overlay_path);

    let (envelope, _) = run_engine_probe(
        project_root,
        PROBE_PIPELINE,
        "probe the flag overlay",
        Duration::from_secs(60),
    )
    .await;
    envelope
}

#[tokio::test(flavor = "multi_thread")]
async fn overlay_under_project_root_is_sandbox_reachable() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    let project_root = temp.path().to_string_lossy().into_owned();

    // The meter harness pins the overlay under `<project>/.burin/` — a registered
    // (writable) workspace root for the in-process loop.
    let overlay_dir = temp.path().join(".burin");
    std::fs::create_dir_all(&overlay_dir).expect("create .burin");
    let overlay = overlay_dir.join("flags-overlay.json");
    std::fs::write(&overlay, r#"{"probe.flag": true}"#).expect("write overlay");

    let result = run_probe(&project_root, &overlay.to_string_lossy()).await;
    assert_eq!(
        result["read_ok"],
        Value::Bool(true),
        "the overlay under the project root must be READABLE in the sandboxed loop (got {result})",
    );
    assert_eq!(
        result["variant"],
        Value::String("on".to_string()),
        "the known flag must be SEEN, not silently OFF due to a SandboxViolation (got {result})",
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn overlay_at_blocked_path_falls_back_to_all_off() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    let project_root = temp.path().to_string_lossy().into_owned();

    // A path OUTSIDE any registered sandbox root (and not even guaranteed to
    // exist). The read must degrade to "" -> ALL-OFF, never crash the loop.
    let blocked = "/etc/burin-flag-overlay-does-not-exist.json";

    let result = run_probe(&project_root, blocked).await;
    assert_eq!(
        result["variant"],
        Value::String("off".to_string()),
        "a sandbox-blocked / missing overlay must resolve ALL-OFF gracefully (got {result})",
    );
}
