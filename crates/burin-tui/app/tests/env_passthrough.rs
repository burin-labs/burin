//! Env-var passthrough integration test for the Rust TUI (#1424).
//!
//! Bucket-2 of the `BURIN_*`/`HARN_*` parity audit is the set of knobs the
//! Node TUI does NOT read itself but forwards to the harn engine
//! (`BURIN_COMPACTION_*`, `BURIN_CTX_MODE`,
//! `BURIN_SEARCH_PROVIDER`, `BURIN_OLLAMA_NUM_CTX`, `BURIN_OTEL_*`,
//! `BURIN_WEB_FETCH_*`, ...). The Node TUI spawns
//! `harn serve acp` as a child process, so the child inherits the parent env
//! and every such knob "just works" without per-var wiring.
//!
//! The Rust TUI runs harn **in-process** on a dedicated thread
//! (`ChannelTransport::spawn` → `run_acp_channel_server`). A spawned thread
//! shares the process's environment (`std::env` is process-global), so the same
//! "inherit, don't re-wire" contract holds. This test proves it end to end with
//! NO model dependency: it sets an arbitrary env var on the parent process
//! BEFORE spawning the engine, runs a tiny fixture pipeline that reads the var
//! via `harness.env.get(...)` (the same accessor the runtime pipelines use) and emits it back, then asserts the value
//! round-trips into the app's message store.
//!
//! Because it needs no LLM, it runs by default (unlike `turn_integration.rs`,
//! whose live branch is `#[ignore]`d behind a running Ollama).

use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{run_core, App, AppInput};
use burin_tui_engine::{
    await_response, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_set_mode_params, AcpClientTransport,
    ChannelTransport, EngineConfig, LocalHostResponder, Transport,
};
use burin_tui_input::KeyMap;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::Value;
use tokio::sync::mpsc::{self, UnboundedReceiver};
use tokio::sync::Mutex;

/// Serializes the env-mutating region so a parallel test cannot clobber the
/// shared process env mid-run. A tokio mutex so the guard can be held across
/// the turn's `.await`s (a `std::sync::Mutex` guard cannot — clippy's
/// `await_holding_lock`).
static ENV_LOCK: Mutex<()> = Mutex::const_new(());

/// The arbitrary "bucket-2" probe var. Any unknown `BURIN_*` knob would do; we
/// use a dedicated name so the test never collides with a real var the host
/// might have set.
const PROBE_VAR: &str = "BURIN_ENV_PASSTHROUGH_PROBE";
const PROBE_VALUE: &str = "ctx-mode=compact;otel=on;passthrough-ok";

#[tokio::test(flavor = "multi_thread")]
async fn bucket2_env_reaches_in_process_engine() {
    let manifest_dir = env!("CARGO_MANIFEST_DIR"); // .../crates/burin-tui/app
    let project_root = std::path::Path::new(manifest_dir)
        .ancestors()
        .nth(3) // app -> burin-tui -> crates -> repo root
        .expect("repo root")
        .to_string_lossy()
        .into_owned();
    let pipeline = format!("{manifest_dir}/tests/fixtures/env_passthrough.harn");

    // Hold the env lock + set the probe var + a unique state dir BEFORE the
    // engine thread spawns, since the engine reads the process env at startup.
    let _guard = ENV_LOCK.lock().await;
    let state_dir = tempfile::TempDir::new().expect("unique HARN_STATE_DIR");
    std::env::set_var("HARN_PROJECT_ROOT", &project_root);
    std::env::set_var("HARN_STATE_DIR", state_dir.path());
    std::env::set_var(PROBE_VAR, PROBE_VALUE);

    let config = EngineConfig::default()
        .with_project_root(&project_root)
        .without_provider_credentials();
    let mut transport = ChannelTransport::spawn_with_config(Some(pipeline), config)
        .expect("spawn deterministic passthrough engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = LocalHostResponder::new();

    let session_id = bring_up_session(&transport, &mut frames, &responder, &project_root).await;
    let mut app = App::new();
    app.session_id = Some(session_id);

    // Drive one prompt turn through the real loop; the fixture ignores the
    // prompt text and emits the env value it read on the engine thread.
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    for key in type_and_submit("probe") {
        key_tx.send(AppInput::Key(key)).expect("queue key");
    }
    drop(key_tx);
    let keymap = KeyMap::defaults();
    let _ = tokio::time::timeout(
        Duration::from_secs(60),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frames,
            &keymap,
            &responder,
            |_app| Ok(()),
        ),
    )
    .await;

    // Clear the probe before the assertion so a panic doesn't leak it.
    std::env::remove_var(PROBE_VAR);

    let assistant_text: String = app
        .timeline
        .messages()
        .filter(|m| matches!(m.role, burin_tui_state::MessageRole::Assistant))
        .map(|m| m.text.clone())
        .collect();
    let timeline_dump: Vec<String> = app
        .timeline
        .messages()
        .map(|m| format!("{:?}:{}", m.role, m.text))
        .collect();
    assert!(
        assistant_text.contains(PROBE_VALUE),
        "the in-process engine should observe the parent process's env          ({PROBE_VAR}={PROBE_VALUE}); got assistant text: {assistant_text:?};          full timeline={timeline_dump:?}"
    );
}

fn type_and_submit(text: &str) -> Vec<KeyEvent> {
    let mut keys: Vec<KeyEvent> = text
        .chars()
        .map(|c| KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE))
        .collect();
    keys.push(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
    keys
}

async fn bring_up_session(
    transport: &ChannelTransport,
    frames: &mut UnboundedReceiver<String>,
    responder: &LocalHostResponder,
    project_root: &str,
) -> String {
    let init_id = transport
        .request("initialize", initialize_params())
        .unwrap();
    await_response(
        frames,
        transport,
        responder,
        init_id,
        Duration::from_secs(30),
    )
    .await
    .expect("initialize response");
    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(project_root, &inherited_session_environment()),
        )
        .unwrap();
    let result = await_response(
        frames,
        transport,
        responder,
        new_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/new response");
    let session_id = result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("sessionId")
        .to_string();
    // Default ACP `ask` clamps the effect ceiling to read_only, which rejects
    // `harness.runtime.emit_response` (`host:mutate`) used by the fixture.
    let mode_id = transport
        .request(
            "session/set_mode",
            session_set_mode_params(&session_id, "code"),
        )
        .unwrap();
    await_response(
        frames,
        transport,
        responder,
        mode_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/set_mode response");
    // Confirm the mode stuck — otherwise emit_response stays blocked by the
    // default ask-mode read_only effect ceiling.
    let list_id = transport
        .request("session/list", serde_json::json!({}))
        .unwrap();
    let list = await_response(
        frames,
        transport,
        responder,
        list_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/list after set_mode");
    let live_mode = list
        .get("sessions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .find(|s| s.get("sessionId").and_then(Value::as_str) == Some(session_id.as_str()))
        .and_then(|s| s.get("currentModeId").and_then(Value::as_str))
        .unwrap_or("<missing>");
    assert_eq!(
        live_mode, "code",
        "session/set_mode code did not stick; live mode is {live_mode:?}; list={list}"
    );
    session_id
}
