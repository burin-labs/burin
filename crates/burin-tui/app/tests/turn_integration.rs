//! Headless integration test for the burin-tui app loop (#1368).
//!
//! Drives the real testable core ([`burin_tui_app::core::run_core`]) end to end:
//! a synthetic "type a prompt + Enter" is fed into the loop over an in-memory
//! key channel while a **real in-process harn engine session** (no subprocess)
//! streams the turn back. We assert the [`TimelineStore`] received streamed
//! assistant text, then render the transcript into a `ratatui` `TestBackend`
//! and snapshot it.
//!
//! ## Provider
//!
//! The turn runs against the minimal `tests/fixtures/echo_turn.harn` pipeline
//! (`llm_call` + `emit_response`) — deliberately NOT `mode/auto.harn`, which has
//! a known empty-text short-circuit for trivial prompts (#1391). The default
//! test replays a deterministic LLM fixture through that real engine. An
//! ignored companion can instead use local **Ollama** (free, offline).
//!
//! ## Gating
//!
//! The replay test runs in the default gate. The live companion is
//! `#[ignore]`d because it needs a running Ollama server / real model, which
//! flakes in CI (matching how `tool_turn_host.rs` gates its live turn). Run it
//! explicitly:
//!
//! ```sh
//! cargo test -p burin-tui-app --test turn_integration -- --ignored --nocapture
//! ```

use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{run_core, App, AppInput};
use burin_tui_app::view;
use burin_tui_engine::{
    await_response, inherited_session_environment, initialize_params,
    session_new_params_with_environment, AcpClientTransport, ChannelTransport, EngineConfig,
    LocalHostResponder, Transport,
};
use burin_tui_input::KeyMap;
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::style::Color;
use ratatui::Terminal;
use serde_json::Value;
use tokio::sync::mpsc::{self, UnboundedReceiver};
use tokio::sync::Mutex;

/// Serializes any test in this file that mutates the shared process
/// environment (`HARN_*`). The harn embedding API reads those vars straight
/// off the process environment — there is no per-session override — so two
/// tests calling `set_var` concurrently would clobber each other's values.
/// An async mutex makes the env-mutating region single-threaded and can be
/// held across the turn's `.await`s (a `std::sync::Mutex` guard cannot — see
/// clippy's `await_holding_lock`); each test still gets its own unique
/// `HARN_STATE_DIR` (see [`harn_state_guard`]) so they never share a state dir
/// even when run one after another.
static HARN_ENV_LOCK: Mutex<()> = Mutex::const_new(());

/// Set the `HARN_*` process env for one test against a fresh, unique state dir,
/// holding [`HARN_ENV_LOCK`] so no other env-mutating test runs concurrently.
/// Returns the held lock guard + the owned `TempDir`; the caller binds both so
/// they live until the test ends (dropping the `TempDir` cleans up the state
/// dir, dropping the guard releases the lock). The guard is awaited and held
/// across the test's later `.await`s — that's why the lock is a tokio mutex.
async fn harn_state_guard(
    project_root: &str,
) -> (tokio::sync::MutexGuard<'static, ()>, tempfile::TempDir) {
    let guard = HARN_ENV_LOCK.lock().await;
    let state_dir = tempfile::TempDir::new().expect("create unique HARN_STATE_DIR");
    std::env::set_var("HARN_PROJECT_ROOT", project_root);
    std::env::set_var("HARN_STATE_DIR", state_dir.path());
    (guard, state_dir)
}

/// First locally-installed Ollama model from a short candidate list, or `None`
/// if the daemon isn't reachable / no candidate is installed.
fn pick_ollama_model() -> Option<String> {
    // A quick blocking probe of the Ollama HTTP tags endpoint. Avoids shelling
    // out and keeps the test self-contained. Any error / non-200 -> fall back.
    let candidates = ["gemma4:26b", "gemma4-128k:latest", "devstral-small-2:24b"];
    let body = ureq_get("http://127.0.0.1:11434/api/tags")?;
    let value: Value = serde_json::from_str(&body).ok()?;
    let installed: Vec<String> = value
        .get("models")?
        .as_array()?
        .iter()
        .filter_map(|m| m.get("name").and_then(Value::as_str).map(str::to_string))
        .collect();
    candidates
        .iter()
        .find(|c| installed.iter().any(|n| n == *c))
        .map(|s| s.to_string())
        .or_else(|| installed.first().cloned())
}

/// Minimal blocking GET with no external HTTP dep: a raw TCP request to a
/// localhost endpoint. Returns the response body on a 200, else `None`. Kept
/// tiny — this is only a "is Ollama up?" probe, not a real client.
fn ureq_get(url: &str) -> Option<String> {
    use std::io::{Read, Write};
    use std::net::TcpStream;
    let host_port = url.strip_prefix("http://")?;
    let (authority, path) = match host_port.find('/') {
        Some(i) => (&host_port[..i], &host_port[i..]),
        None => (host_port, "/"),
    };
    let mut stream = TcpStream::connect(authority).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    let req = format!("GET {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut raw = String::new();
    stream.read_to_string(&mut raw).ok()?;
    // Split headers/body on the blank line; require a 200.
    let status_ok = raw
        .lines()
        .next()
        .map(|l| l.contains(" 200 "))
        .unwrap_or(false);
    if !status_ok {
        return None;
    }
    let body = raw.split("\r\n\r\n").nth(1)?.to_string();
    // The body may be chunked; for the tags endpoint we just need to find the
    // JSON object, so grab from the first `{` to the last `}`.
    let start = body.find('{')?;
    let end = body.rfind('}')?;
    Some(body[start..=end].to_string())
}

/// Build the key-event sequence for "type `text` then press Enter".
fn type_and_submit(text: &str) -> Vec<KeyEvent> {
    let mut keys: Vec<KeyEvent> = text
        .chars()
        .map(|c| KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE))
        .collect();
    keys.push(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
    keys
}

/// Drain a fixed-size frame burst from the engine into the loop after the keys
/// are submitted, with an inactivity timeout so the test never hangs. Returns
/// once the loop exits (we close the key channel after submission and rely on
/// the loop's terminal-state handling + a watchdog to stop it).
async fn drive_turn(
    app: &mut App,
    transport: &ChannelTransport,
    keys: Vec<KeyEvent>,
    frames: &mut UnboundedReceiver<String>,
    responder: &LocalHostResponder,
) {
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    for key in keys {
        key_tx.send(AppInput::Key(key)).expect("queue key");
    }
    // Drop the sender after queueing the prompt + Enter. `run_core` drains the
    // queued keys (submitting the prompt), sees the key channel close, and then
    // keeps servicing engine frames until the turn reaches its terminal event
    // (response/error), at which point — keys gone, no turn active — it exits.
    // The outer timeout is a safety net so a hung model never hangs the suite.
    drop(key_tx);
    let keymap = KeyMap::defaults();

    tokio::time::timeout(
        Duration::from_secs(180),
        run_core(app, transport, key_rx, frames, &keymap, responder, |_app| {
            Ok(())
        }),
    )
    .await
    .expect("turn did not reach a terminal event")
    .expect("app loop failed");
}

#[tokio::test(flavor = "multi_thread")]
async fn scripted_prompt_turn_streams_assistant_text_and_renders() {
    exercise_prompt_turn(false).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unrecognised_call_payload_is_reported_not_rendered_as_prose() {
    let app = exercise_parse_recovery_turn("inspect the review scripts").await;
    let assistant: String = app
        .timeline
        .messages()
        .filter(|message| message.role == burin_tui_state::MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect();
    assert!(assistant.contains("Recovered."), "transcript: {assistant}");
    assert!(
        !assistant.contains(r#"{"ops""#),
        "malformed payload must leave assistant prose: {assistant}"
    );
    let calls: Vec<_> = app.timeline.tool_calls().collect();
    assert_eq!(
        calls.len(),
        1,
        "only the repaired call may dispatch: {calls:?}"
    );
    assert_eq!(calls[0].name, "look");
    assert_eq!(calls[0].status, burin_tui_state::ToolStatus::Ok);
    assert_eq!(
        app.timeline.iter().filter(|item| matches!(
            &item.kind,
            burin_tui_state::TimelineKind::Advisory(advisory) if advisory.kind == "parse_guidance"
        )).count(),
        1,
        "the attempt must be reported once"
    );
    for accessible in [false, true] {
        for density in burin_tui_state::TranscriptDensity::ALL {
            let exported = burin_tui_state::transcript_markdown(app.timeline.iter(), density);
            assert!(
                exported.contains("Recovered."),
                "export lost the recovered answer: {exported}"
            );
            assert!(
                !exported.contains("bundle"),
                "export exposed internal parse guidance: {exported}"
            );
            assert!(
                !exported.contains(r#"{"ops""#),
                "export retained the payload: {exported}"
            );
            let screen = render_parse_recovery_turn(&app, accessible, density);
            assert!(
                screen.contains("Recovered."),
                "the screen must show the recovered answer:\n{screen}"
            );
            assert!(
                !screen.contains("parse fix") && !screen.contains("bundle"),
                "the screen exposed internal parse guidance:\n{screen}"
            );
            assert!(
                !screen.contains(r#"{"ops""#),
                "payload leaked into screen:\n{screen}"
            );
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_source_example_stays_prose_without_parse_repair() {
    let app = exercise_parse_recovery_turn("documentation control").await;
    let assistant: String = app
        .timeline
        .messages()
        .filter(|message| message.role == burin_tui_state::MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect();
    assert!(
        assistant.contains(r#"bundle{"ops":[]}"#),
        "source was lost: {assistant}"
    );
    assert_eq!(app.timeline.tool_calls().count(), 0);
    let screen =
        render_parse_recovery_turn(&app, false, burin_tui_state::TranscriptDensity::Standard);
    assert!(
        !screen.contains("parse fix"),
        "source triggered repair:\n{screen}"
    );
    assert!(
        screen.contains("bundle"),
        "source example missing:\n{screen}"
    );
}

async fn exercise_parse_recovery_turn(prompt: &str) -> App {
    let manifest_dir = env!("CARGO_MANIFEST_DIR");
    let project_root = std::path::Path::new(manifest_dir)
        .ancestors()
        .nth(3)
        .expect("repo root")
        .to_string_lossy()
        .into_owned();
    let (_guard, _state_dir) = harn_state_guard(&project_root).await;
    let config = EngineConfig::default()
        .with_project_root(&project_root)
        .without_provider_credentials();
    let pipeline = format!("{manifest_dir}/tests/fixtures/parse_recovery_turn.harn");
    let mut transport = ChannelTransport::spawn_with_config(Some(pipeline), config)
        .expect("spawn parser recovery engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = LocalHostResponder::new();
    let mut app = App::new();
    app.session_id =
        Some(bring_up_session(&transport, &mut frames, &responder, &project_root).await);
    drive_turn(
        &mut app,
        &transport,
        type_and_submit(prompt),
        &mut frames,
        &responder,
    )
    .await;
    assert!(!app.timeline.is_streaming(), "turn must finish");
    assert_eq!(app.active_prompt_id, None);
    let errors: Vec<_> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice)
                if notice.level == burin_tui_state::NoticeLevel::Error =>
            {
                Some(&notice.text)
            }
            _ => None,
        })
        .collect();
    assert!(
        errors.is_empty(),
        "the pipeline assertions must succeed: {errors:?}"
    );
    app
}

fn render_parse_recovery_turn(
    app: &App,
    accessible: bool,
    density: burin_tui_state::TranscriptDensity,
) -> String {
    let mut model = app.view();
    model.build_identity = "";
    let mut config = burin_tui_render::RenderConfig::default().with_density(density);
    config.accessible = accessible;
    let mut terminal = Terminal::new(TestBackend::new(140, 60)).expect("backend");
    terminal
        .draw(|frame| {
            let _ = view::draw(frame, &model, &config);
        })
        .expect("draw");
    backend_to_string(terminal.backend())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a live Ollama server; run explicitly with --ignored"]
async fn prompt_turn_streams_assistant_text_and_renders() {
    exercise_prompt_turn(true).await;
}

async fn exercise_prompt_turn(allow_live_model: bool) {
    // Locate the workspace + fixture pipeline relative to this test file.
    let manifest_dir = env!("CARGO_MANIFEST_DIR"); // .../crates/burin-tui/app
    let project_root = std::path::Path::new(manifest_dir)
        .ancestors()
        .nth(3) // app -> burin-tui -> crates -> repo root
        .expect("repo root")
        .to_string_lossy()
        .into_owned();
    let pipeline = format!("{manifest_dir}/tests/fixtures/echo_turn.harn");

    // Unique per-test `HARN_STATE_DIR` (a fresh TempDir) + a held process-env
    // lock so a parallel env-mutating test can't clobber these vars or share
    // the state dir. Keep `state_dir` bound: dropping it removes the dir.
    let (_env_lock, state_dir) = harn_state_guard(&project_root).await;

    let model =
        if allow_live_model {
            Some(pick_ollama_model().expect(
                "live turn test requires a reachable Ollama server with an installed model",
            ))
        } else {
            None
        };
    let live = allow_live_model;
    if let Some(model) = &model {
        eprintln!("[turn-test] LIVE Ollama path — model = {model}");
        std::env::set_var("HARN_LLM_PROVIDER", "ollama");
        std::env::set_var("HARN_LLM_MODEL", model);
    } else {
        eprintln!("[turn-test] deterministic LLM-replay path");
    }

    let mut app = App::new();
    let mut transport = if live {
        ChannelTransport::spawn(Some(pipeline))
    } else {
        let mock_path = state_dir.path().join("turn-replay.jsonl");
        let fixture = serde_json::json!({
            "match": "*",
            "consume_match": false,
            "text": "ready"
        });
        std::fs::write(&mock_path, format!("{fixture}\n")).expect("write replay fixture");
        let config = EngineConfig {
            llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock_path),
            ..EngineConfig::default()
        }
        .with_project_root(&project_root)
        .without_provider_credentials();
        ChannelTransport::spawn_with_config(Some(pipeline), config)
            .expect("spawn deterministic replay engine")
    };
    let mut frames = transport.take_frames().expect("frames");
    let responder = LocalHostResponder::new();

    let session_id = bring_up_session(&transport, &mut frames, &responder, &project_root).await;
    app.session_id = Some(session_id);

    drive_turn(
        &mut app,
        &transport,
        type_and_submit("Say the single word: ready"),
        &mut frames,
        &responder,
    )
    .await;

    // Prove the user submission crossed the real loop and ACP engine, streamed
    // assistant text into the canonical timeline, and reached a terminal turn.
    let texts: Vec<String> = app
        .timeline
        .messages()
        .map(|m| format!("{:?}: {}", m.role, m.text))
        .collect();
    eprintln!("[turn-test] transcript:\n{}", texts.join("\n"));
    let assistant_text: String = app
        .timeline
        .messages()
        .filter(|m| matches!(m.role, burin_tui_state::MessageRole::Assistant))
        .map(|m| m.text.clone())
        .collect();
    assert!(
        !assistant_text.trim().is_empty(),
        "expected streamed assistant text from the turn; transcript: {texts:?}"
    );
    if !live {
        assert!(
            assistant_text.contains("ready"),
            "replay response should reach the transcript: {texts:?}"
        );
    }
    assert!(!app.timeline.is_streaming(), "turn should be finalized");
    assert_eq!(app.active_prompt_id, None);

    // This snapshot proves the end-to-end turn and rendering shape, while
    // focused render tests own duration formatting. Pin that independently
    // tested field so runner load cannot change the snapshot at a second
    // boundary.
    if !live {
        let assistant_id = app
            .timeline
            .messages()
            .filter(|message| matches!(message.role, burin_tui_state::MessageRole::Assistant))
            .map(|message| message.id.clone())
            .last()
            .expect("completed replay has an assistant message");
        app.timeline.set_message_turn_duration(&assistant_id, 0);
    }

    // --- Render the transcript into a TestBackend (both paths) ---------------
    // Live model text is nondeterministic, so we only snapshot the deterministic
    // replay path; for the live path we assert the backend renders
    // without panic and contains the user bubble.
    let config = burin_tui_render::RenderConfig::default();
    // Neutralize the turn's wall-clock the same way the build-identity chip is
    // neutralized below: the `worked for Ns` header suffix is real elapsed
    // time, so a loaded runner renders `1s` where an idle one renders `0s` and
    // the snapshot reds on machine load rather than on behavior. Pinning it to
    // zero keeps the suffix in the snapshot, so the feature is still asserted.
    let timed: Vec<String> = app
        .timeline
        .messages()
        .filter(|m| m.turn_duration_ms.is_some())
        .map(|m| m.id.clone())
        .collect();
    for id in &timed {
        app.timeline.set_message_turn_duration(id, 0);
    }
    let mut model = app.view();
    // Neutralize the non-deterministic build-identity chip (live git SHA/dirty)
    // so the header snapshot stays stable across commits.
    model.build_identity = "";
    let mut terminal = Terminal::new(TestBackend::new(60, 16)).expect("backend");
    terminal
        .draw(|f| {
            let _ = view::draw(f, &model, &config);
        })
        .expect("draw");
    let backend = terminal.backend();
    assert_row_cell_colors(
        backend,
        0,
        "burin",
        config.palette.on_emphasis,
        config.palette.accent,
    );
    let header = backend_row_to_string(backend, 0);
    assert!(
        !header.contains("mode: agent") && !header.contains("theme: auto"),
        "default mode and theme should not clutter the header: {header:?}"
    );
    assert_row_cell_colors(
        backend,
        0,
        "idle",
        config.palette.success,
        config.palette.surface_muted,
    );

    if live {
        let rendered = backend_to_string(backend);
        assert!(
            rendered.contains("You") && rendered.contains("ready"),
            "transcript should render the user prompt; got:\n{rendered}"
        );
    } else {
        // Duration and its compensating right padding vary with runner load.
        insta::with_settings!({filters => vec![
            (r"│ Burin worked for \d+[hms](?: \d+[ms])? +│", "│ Burin worked for [duration] │"),
        ]}, {
            insta::assert_snapshot!("scripted_turn_transcript", backend);
        });
    }
}

/// Assert the first visible cell of `needle` in row `y` uses exact colors.
fn assert_row_cell_colors(
    backend: &TestBackend,
    y: u16,
    needle: &str,
    expected_fg: Color,
    expected_bg: Color,
) {
    let x = find_row_cell(backend, y, needle);
    let cell = &backend.buffer()[(x, y)];
    assert_eq!(
        cell.fg, expected_fg,
        "foreground for {needle:?} at ({x}, {y})"
    );
    assert_eq!(
        cell.bg, expected_bg,
        "background for {needle:?} at ({x}, {y})"
    );
}

fn find_row_cell(backend: &TestBackend, y: u16, needle: &str) -> u16 {
    let buffer = backend.buffer();
    let area = buffer.area;
    let target: Vec<String> = needle.chars().map(|ch| ch.to_string()).collect();
    assert!(!target.is_empty(), "needle must not be empty");
    assert!(
        y < area.height,
        "row {y} outside backend height {}",
        area.height
    );

    let max_x = area.width.saturating_sub(target.len() as u16);
    for x in 0..=max_x {
        if target
            .iter()
            .enumerate()
            .all(|(offset, symbol)| buffer[(x + offset as u16, y)].symbol() == symbol)
        {
            return x;
        }
    }
    panic!(
        "did not find {needle:?} in row {y}: {:?}",
        backend_row_to_string(backend, y)
    );
}

fn backend_row_to_string(backend: &TestBackend, y: u16) -> String {
    let buffer = backend.buffer();
    let area = buffer.area;
    let mut out = String::new();
    for x in 0..area.width {
        out.push_str(buffer[(x, y)].symbol());
    }
    out
}

/// Flatten a `TestBackend` buffer into a newline-joined string of cell symbols.
fn backend_to_string(backend: &TestBackend) -> String {
    let buffer = backend.buffer();
    let area = buffer.area;
    let mut out = String::new();
    for y in 0..area.height {
        for x in 0..area.width {
            out.push_str(buffer[(x, y)].symbol());
        }
        out.push('\n');
    }
    out
}

/// Drive `initialize` + `session/new` and return the session id.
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
    result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("sessionId")
        .to_string()
}
