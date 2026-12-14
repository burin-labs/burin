//! Proves the authoritative post-edit parse-reject gate rejects + restores a
//! clean->broken edit under the REAL in-process engine FS sandbox, where
//! `workspace_roots` is enforced (= the session project root). A `harn test` unit
//! pass cannot enforce `workspace_roots`, so it cannot guarantee the gate's
//! pre-edit scratch stays inside the roots; only this engine probe does.
//!
//! It drives the committed wrapper pipeline
//! `Sources/BurinCore/Resources/pipelines/infra/authoritative-reject-probe.harn`
//! (which imports the real `edit-dispatch` seam) through `ChannelTransport` in
//! `code` mode, with a capability-faithful `zig` shim on PATH so `zig ast-check`
//! exits 0 on the clean pre-image and reports one located error on the broken
//! post-edit bytes, and asserts the typed edit-failure receipt
//! (`authoritative_parse_regression`) plus exact rollback.

#![cfg(unix)]

harn_hostlib::process_guardian_test_fixture!();

use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::Duration;

use burin_tui_engine::{
    await_response, decode_frame, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_prompt_params, session_set_mode_params,
    AcpClientTransport, ChannelTransport, EngineConfig, RenderEvent, Transport,
    BURIN_SANDBOX_CONFIG_ENV,
};
use burin_tui_host::BurinHostResponder;
use serde_json::Value;
use tokio::sync::Mutex;
use tokio::time::{timeout_at, Instant};

#[allow(dead_code)]
mod common;

use common::EnvGuard;

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const CLEAN_BYTES: &str = "const std = @import(\"std\");\n";

// PATH is deliberately NOT in the guard list (EnvGuard removes what it guards, and
// the engine's process-exec needs a working PATH); it is saved/restored by hand.
const HARN_ENV_VARS: [&str; 5] = [
    "HARN_PROJECT_ROOT",
    "HARN_STATE_DIR",
    "BURIN_FLAGS_LOCAL_FILE",
    "BURIN_REJECT_PROBE_TARGET",
    BURIN_SANDBOX_CONFIG_ENV,
];

/// A capability-faithful `zig` shim: `zig ast-check <FILE>` exits 0 on the clean
/// pre-image bytes and reports one located error (exit 1) once the file carries
/// the broken `fn broken(` post-edit bytes — deciding purely off file content, so
/// the same command serves both the pre-image scratch and the post-edit file.
const ZIG_SHIM: &str = r#"#!/bin/sh
if [ "$1" != "ast-check" ]; then
  exit 0
fi
file="$2"
if grep -q 'fn broken(' "$file" 2>/dev/null; then
  printf 'broken\n' >> "$0.calls"
  echo "$file:2:11: error: expected type expression" 1>&2
  exit 1
fi
printf 'clean\n' >> "$0.calls"
exit 0
"#;

/// Spawn a COMMITTED pipeline by path (so its relative imports of the real
/// `edit-dispatch` module resolve) and return the emitted JSON envelope. A
/// path-taking sibling of `common::run_engine_probe`, which only accepts inline
/// source written to a throwaway temp dir.
async fn run_committed_pipeline(project_root: &str, pipeline_path: &str, prompt: &str) -> Value {
    let mut config = EngineConfig::default()
        .with_project_root(project_root)
        .without_provider_credentials();
    // This test is about the authoritative parse-regression contract under
    // enforced workspace roots, not about OS confinement. The confined default
    // is requested even from `EngineConfig::default()`, and on a host with no
    // backend it refuses to spawn any child, so the `zig` shim never runs and
    // the probe reports no reason at all rather than the reject it asserts.
    // On a host that CAN confine this changes nothing.
    burin_tui_engine::relax_sandbox_profile_for_host(&mut config.sandbox);
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline_path.to_string()), config)
            .expect("spawn engine on the committed wrapper pipeline");
    let mut frames = transport.take_frames().expect("frames");
    // The production host serves runtime.read_resource (the language catalog resolves
    // for real) and captures runtime.set_result — the null LocalHostResponder does
    // neither, mirroring the headless/app engine drivers.
    let responder = BurinHostResponder::new(project_root);

    let init_id = transport
        .request("initialize", initialize_params())
        .expect("initialize request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        init_id,
        STARTUP_TIMEOUT,
    )
    .await
    .expect("initialize response");

    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(project_root, &inherited_session_environment()),
        )
        .expect("session/new request");
    let new_result = await_response(&mut frames, &transport, &responder, new_id, STARTUP_TIMEOUT)
        .await
        .expect("session/new response");
    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("session id");

    // A new ACP session defaults to `ask` mode (ActWithApproval clamps
    // side_effect_level to read_only), which would deny the wrapper's edit. Switch
    // to `code` mode — which grants workspace writes — WITHOUT widening sandbox
    // roots, so the enforced-roots falsification stays honest.
    let mode_id = transport
        .request(
            "session/set_mode",
            session_set_mode_params(session_id, "code"),
        )
        .expect("session/set_mode request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        mode_id,
        STARTUP_TIMEOUT,
    )
    .await
    .expect("session/set_mode response");

    let prompt_id = transport
        .request("session/prompt", session_prompt_params(session_id, prompt))
        .expect("session/prompt request");
    let expires_at = Instant::now() + Duration::from_secs(120);
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => panic!("engine frame stream closed before prompt response id={prompt_id}"),
            Err(_) => panic!("timed out waiting for prompt response id={prompt_id}"),
        };
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                transport
                    .pump_host_request(&responder, id, &method, &params)
                    .expect("host reply");
            }
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => break,
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => panic!("engine exited: {reason:?}"),
            _ => {}
        }
    }
    // The wrapper surfaces its envelope via `runtime.set_result` (captured by the
    // production host), not a UI chunk — read and parse that.
    let payload = responder
        .take_result()
        .expect("wrapper did not set a result");
    let json = payload
        .as_str()
        .unwrap_or_else(|| panic!("set_result payload is not a string: {payload}"));
    serde_json::from_str(json)
        .unwrap_or_else(|error| panic!("probe emitted non-JSON: {error}\n{json}"))
}

fn committed_wrapper_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(
        "../../../Sources/BurinCore/Resources/pipelines/infra/authoritative-reject-probe.harn",
    )
}

#[tokio::test(flavor = "multi_thread")]
async fn authoritative_reject_rejects_and_restores_under_enforced_roots() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);
    let saved_path = std::env::var_os("PATH");

    let temp = tempfile::TempDir::new().expect("temp project");
    // Canonicalize so the project root and the edit target agree on the macOS
    // /var -> /private/var symlink; otherwise the gate's workspace-scope check sees
    // the target as "outside the workspace root" and the rollback write is refused.
    let project_dir = temp
        .path()
        .canonicalize()
        .expect("canonicalize project root");
    let project_root = project_dir.to_string_lossy().into_owned();

    // Capability-faithful `zig` shim on PATH.
    let bin = project_dir.join("bin");
    std::fs::create_dir_all(&bin).expect("create bin");
    let zig = bin.join("zig");
    std::fs::write(&zig, ZIG_SHIM).expect("write zig shim");
    std::fs::set_permissions(&zig, std::fs::Permissions::from_mode(0o755)).expect("chmod zig");
    let prepended = match &saved_path {
        Some(existing) => format!("{}:{}", bin.to_string_lossy(), existing.to_string_lossy()),
        None => bin.to_string_lossy().into_owned(),
    };
    std::env::set_var("PATH", prepended);

    // Exercise the default policy, with all scratch and state confined to the project.
    std::env::set_var("HARN_PROJECT_ROOT", &project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));

    // The edit target lives under the enforced project root.
    // Derive the target from the CANONICAL project dir so its path shares the
    // /private/var prefix with the workspace root (the gate's rollback scope check
    // compares them literally).
    let target = project_dir.join("target.zig");
    std::env::set_var(
        "BURIN_REJECT_PROBE_TARGET",
        target.to_string_lossy().into_owned(),
    );

    let wrapper = committed_wrapper_path();
    let result = run_committed_pipeline(
        &project_root,
        &wrapper.to_string_lossy(),
        "run the authoritative reject probe",
    )
    .await;

    // Restore PATH (the guard restores the rest).
    match saved_path {
        Some(value) => std::env::set_var("PATH", value),
        None => std::env::remove_var("PATH"),
    }

    assert_eq!(
        result["reason_code"],
        Value::String("authoritative_parse_regression".to_string()),
        "under enforced workspace_roots a clean->broken edit MUST reject via the typed authoritative \
         parse-regression contract (got {result})",
    );
    assert_eq!(
        result["rollback"],
        Value::String("completed".to_string()),
        "the rejected edit's rollback MUST complete (rollback_error={:?}, got {result})",
        result["rollback_error"],
    );
    assert_eq!(
        result["final_bytes"],
        Value::String(CLEAN_BYTES.to_string()),
        "a rejected edit MUST roll the file back to the exact clean pre-edit bytes (got {result})",
    );
    let checker_calls = std::fs::read_to_string(bin.join("zig.calls"))
        .expect("the actual checker must execute, not only resolve on PATH");
    assert!(checker_calls.lines().any(|line| line == "clean"));
    assert!(checker_calls.lines().any(|line| line == "broken"));
}
