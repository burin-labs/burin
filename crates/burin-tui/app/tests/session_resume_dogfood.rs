//! Durable session resume across a process boundary (#6267).
//!
//! The invariant: **every session the picker can list must load.** Before this
//! test existed, listing and loading answered from two different stores — the
//! picker from the canonical Harn session store, `session/load` from the
//! observability event log — so the product listed sessions it then refused to
//! open with `unknown session`.
//!
//! Nothing cheaper than a second engine can catch that. The unit tests assert
//! the outbound `session/load` frame and stop; a loader that rejects every id
//! passes them unchanged. So this drives the REAL in-process Harn engine twice
//! over one project root:
//!
//!   1. engine A: bring up a session, run its persistence seed and a real
//!      prompt turn through `run_core`, shut the transport down (`/quit`);
//!   2. engine B: a fresh engine restores that id via `session/load` and must
//!      hand back the transcript.
//!
//! The turn runs against `tests/fixtures/echo_turn.harn` with a deterministic
//! LLM replay fixture (the substrate `turn_integration.rs` established), so
//! there is no provider spend and no network.
//!
//! ## Regression provenance
//!
//! The fix is Harn-side (harn#6698: `session/load` falls back to the canonical
//! store, the same oracle `session/list` answers from). Against the pinned harn
//! v0.10.97 this test fails with the reported
//! `session/load error [-32602]: unknown session: <id>`. Burin now pins Harn
//! v0.10.109, which contains harn#6698, so this runs in the default test suite.
//!
//! Run it directly with:
//!
//! ```sh
//! make test ARGS='-p burin-tui-app --test session_resume_dogfood'
//! ```

use std::path::Path;
use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{apply_action, run_core, Action, App, AppInput};
use burin_tui_engine::{
    bring_up, BringUpConfig, ChannelTransport, EngineConfig, LocalHostResponder,
    StartupSessionRequest, Transport,
};
use burin_tui_input::KeyMap;
use burin_tui_util::session_catalog::load_project_sessions;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::json;
use tokio::sync::mpsc::{self, UnboundedReceiver};

/// Distinctive text so the restored-transcript assertion cannot pass on an
/// incidental substring of some other frame.
const TRANSCRIPT_MARKER: &str = "the conversation from before the restart";

fn fixture_pipeline() -> String {
    format!(
        "{}/tests/fixtures/echo_turn.harn",
        env!("CARGO_MANIFEST_DIR")
    )
}

fn replay_engine_config(project_root: &str, mock_path: &std::path::Path) -> EngineConfig {
    let fixture = json!({ "match": "*", "consume_match": false, "text": "ready" });
    std::fs::write(mock_path, format!("{fixture}\n")).expect("write replay fixture");
    EngineConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock_path.to_path_buf()),
        ..EngineConfig::default()
    }
    .with_project_root(project_root)
    .without_provider_credentials()
}

/// Type `text` + Enter into the real loop and let the turn settle, exactly as
/// `turn_integration.rs` drives it. Closing the key channel after the prompt
/// lets `run_core` finish the turn and exit; the timeout is a safety net.
async fn drive_turn(
    app: &mut App,
    transport: &ChannelTransport,
    text: &str,
    frames: &mut UnboundedReceiver<String>,
    responder: &LocalHostResponder,
) {
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    for key in text
        .chars()
        .map(|c| KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE))
        .chain(std::iter::once(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )))
    {
        key_tx.send(AppInput::Key(key)).expect("queue key");
    }
    drop(key_tx);
    let keymap = KeyMap::defaults();
    let _ = tokio::time::timeout(
        Duration::from_secs(180),
        run_core(app, transport, key_rx, frames, &keymap, responder, |_app| {
            Ok(())
        }),
    )
    .await;
}

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

fn session_times(store: &rusqlite::Connection, session_id: &str) -> (i64, i64) {
    store
        .query_row(
            "SELECT created_at_ms, updated_at_ms FROM sessions WHERE id = ?1",
            [session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("read the session's times")
}

#[tokio::test(flavor = "multi_thread")]
async fn every_session_the_picker_lists_loads_after_a_process_boundary() {
    let env = EnvGuard::new(&[
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_PROVIDERS_CONFIG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "BURIN_PROVIDER_CATALOG",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
    ]);

    let project = tempfile::Builder::new()
        .prefix("burin-resume-")
        .tempdir()
        .expect("project tempdir");
    let project_root = project.path().to_string_lossy().into_owned();
    env.set(
        "HARN_HOST_PROVIDERS_CONFIG",
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Sources/BurinCore/Resources/providers.toml"),
    );
    env.remove("HARN_PROVIDERS_CONFIG");
    env.set("HARN_LLM_PROVIDER", "openai");
    env.set("HARN_LLM_MODEL", "gpt-6-luna");
    env.set(
        "BURIN_PROVIDER_CATALOG",
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"),
    );
    env.set("HARN_PROJECT_ROOT", &project_root);
    // Deliberately NOT setting HARN_STATE_DIR. The product default puts both the
    // canonical session store and the runtime state under `<project>/.harn`, and
    // the point of this test is that listing and loading agree at that default.
    env.remove("HARN_STATE_DIR");

    let pipeline = fixture_pipeline();
    let mock_path = project.path().join("turn-replay.jsonl");

    // --- engine A: open a session, seed persistence, run a turn, quit -------
    // On macOS the tempdir is spelled `/var/...` but resolves to `/private/var/...`.
    // The raw spelling goes to the engine and the app on purpose; the picker
    // lists with the root the app recorded, as the product's picker does.
    let (session_id, app_root) = {
        let mut transport = ChannelTransport::spawn_with_config(
            Some(pipeline.clone()),
            replay_engine_config(&project_root, &mock_path),
        )
        .expect("spawn engine A");
        let mut frames = transport.take_frames().expect("frames A");
        let responder = LocalHostResponder::new();

        let brought_up = bring_up(
            &transport,
            &mut frames,
            &responder,
            &project_root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: Some("openai:gpt-6-luna".into()),
                set_mode: None,
                environment_policy: Some(burin_tui_engine::inherited_session_environment()),
            },
        )
        .await
        .expect("bring up a new session");
        assert!(
            brought_up.image_input_supported,
            "the new vision session accepts images before restart"
        );

        let mut app = App::new_with_project_root(project_root.clone());
        app.session_id = Some(brought_up.session_id.clone());
        app.host_session_controls
            .set_selected_model("openai", "gpt-6-luna", 128_000, None);
        // The product's own session-open persistence seed (main.rs runs this
        // through `apply_session_startup`); it is what puts the row the picker
        // later lists into the canonical store.
        app.initialize_session_persistence();

        drive_turn(
            &mut app,
            &transport,
            "Say the single word: ready",
            &mut frames,
            &responder,
        )
        .await;

        let assistant: String = app
            .timeline
            .messages()
            .filter(|message| matches!(message.role, burin_tui_state::MessageRole::Assistant))
            .map(|message| message.text.clone())
            .collect();
        assert!(
            assistant.contains("ready"),
            "the turn must actually run before resume means anything; got {assistant:?}"
        );

        transport.shutdown().expect("shut engine A down");
        (brought_up.session_id, app.project_root.clone())
    };

    // The picker's own source of truth must list the session that just ran.
    assert_eq!(
        Path::new(&app_root),
        std::fs::canonicalize(&project_root).expect("canonical project"),
        "the app must record the spelling the engine binds"
    );
    let catalog = load_project_sessions(&app_root, 50).expect("list project sessions");
    let listed: Vec<String> = catalog
        .entries
        .iter()
        .map(|entry| entry.id.clone())
        .collect();
    assert!(
        listed.iter().any(|id| id == &session_id),
        "the sessions picker must list {session_id}; it listed {listed:?}"
    );
    // Stand in for Harn's transcript journal. The interactive product does not
    // write message rows itself — `persist_interactive_turn` supplies metadata
    // and usage only, and leaves the ordered chronology to Harn's journal, which
    // an `agent_loop` pipeline installs. `echo_turn.harn` is deliberately a bare
    // `llm_call`, so this test appends the row that journal would have written.
    // What is under test here is the restore path, not who wrote the row.
    {
        use harn_session_store::{AppendEvent, SessionEventKind, SessionStore};
        let store = burin_tui_util::session_catalog::open_canonical_store(
            burin_tui_util::session_catalog::canonical_session_store_path(&app_root),
        )
        .expect("open the canonical store the picker reads");
        store
            .append(
                &session_id,
                AppendEvent::new(
                    SessionEventKind::Message,
                    json!({
                        "transcript_event": {
                            "kind": "message",
                            "role": "assistant",
                            "visibility": "public",
                            "text": TRANSCRIPT_MARKER,
                        }
                    }),
                )
                .with_actor("assistant"),
            )
            .await
            .expect("append the transcript row a journal-backed turn would leave");
    }

    // --- engine B: a fresh runtime must load what the picker listed --------
    let mut transport = ChannelTransport::spawn_with_config(
        Some(pipeline),
        replay_engine_config(&project_root, &mock_path),
    )
    .expect("spawn engine B");
    let mut frames = transport.take_frames().expect("frames B");
    let responder = LocalHostResponder::new();

    let restored = bring_up(
        &transport,
        &mut frames,
        &responder,
        &project_root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::Load {
                session_id: session_id.clone(),
            },
            new_session_model: None,
            set_mode: None,
            environment_policy: Some(burin_tui_engine::inherited_session_environment()),
        },
    )
    .await
    .unwrap_or_else(|error| {
        panic!("every session the picker lists must load; {session_id} failed: {error:#}")
    });

    // A load that merely returns without error is not a resume: the failing
    // builds started fine and presented an empty conversation.
    let replayed = format!("{:?}", restored.replay_events);
    assert!(
        replayed.contains(TRANSCRIPT_MARKER),
        "session/load must replay the prior conversation, not just accept the id; \
         replayed: {replayed}"
    );
    let mut app = App::new_with_project_root(project_root.clone());
    app.image_input_supported = restored.image_input_supported;
    app.adopt_loaded_session_snapshot(&session_id, restored.restore_result.as_ref().unwrap());
    assert_eq!(
        app.host_session_controls
            .selected_model()
            .harn_selector()
            .as_deref(),
        Some("openai:gpt-6-luna"),
        "the product restored the vision selection"
    );

    // --- a chat begun long ago counts as used once a message is sent in it --
    let database = burin_tui_util::session_catalog::canonical_session_store_path(&app_root);
    assert!(database.starts_with(std::fs::canonicalize(project.path()).unwrap()));
    let store = rusqlite::Connection::open(&database).expect("open the made-up store");
    store.busy_timeout(Duration::from_secs(10)).unwrap();
    let now_ms = i64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap();
    let long_ago = now_ms - 31 * DAY_MS;
    store
        .execute(
            "UPDATE sessions SET created_at_ms = ?1, updated_at_ms = ?1 WHERE id = ?2",
            rusqlite::params![long_ago, session_id],
        )
        .expect("age the session");
    assert_eq!(session_times(&store, &session_id), (long_ago, long_ago));
    drive_turn(
        &mut app,
        &transport,
        "Say it once more: ready",
        &mut frames,
        &responder,
    )
    .await;
    let (began, used) = session_times(&store, &session_id);
    assert_eq!(began, long_ago, "the day it began does not move");
    assert!(used >= now_ms, "sending a message is a use: {used}");
    drop(store);

    std::fs::write(Path::new(&project_root).join("resume.png"), b"image").unwrap();
    app.composer.insert_str("/image resume.png");
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert_eq!(
        app.composer.images().len(),
        1,
        "the resumed vision session must attach an image"
    );

    transport.shutdown().expect("shut engine B down");
    drop(app);

    let receipt = burin_tui_util::history_retention::sweep_project(
        &app_root,
        &burin_tui_util::history_retention::HistoryRetentionConfig::default(),
        std::time::SystemTime::now(),
    );
    assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
    let left = load_project_sessions(&app_root, 50).expect("list project sessions");
    assert!(
        left.entries.iter().any(|entry| entry.id == session_id),
        "the clean-up removed a chat that was just used"
    );
}
