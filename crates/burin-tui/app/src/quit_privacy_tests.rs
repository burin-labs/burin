//! Drive the production outer loop, including retirement and exit together.

use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::Overlay;
use burin_tui_util::{privacy_profile, test_env::EnvGuard, test_gate::BlockedWork};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

#[test]
fn resume_hint_names_only_a_retained_session_and_quotes_the_project() {
    use harn_session_store::{AppendEvent, SessionEventKind, SessionStore};
    let root = tempfile::tempdir().unwrap();
    let project = root.path().join("a project");
    std::fs::create_dir(&project).unwrap();
    let project = project.to_string_lossy().into_owned();
    let seed = burin_tui_util::conversation_store::InteractiveConversationSeed {
        session_id: "resume-test",
        parent_session_id: None,
        title: None,
        provider: "openai",
        model: "test",
        source: "tui",
    };
    burin_tui_util::conversation_store::persist_interactive_session_open(&project, &seed).unwrap();
    let database = burin_tui_util::session_catalog::canonical_session_store_path(&project);
    let store = burin_tui_util::session_catalog::open_canonical_store(&database).unwrap();
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(store.append(
            "resume-test",
            AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({"text":"work"}),
            ),
        ))
        .unwrap();
    let workspaces: [(Vec<String>, bool, bool); 3] = [
        (vec![project.clone()], false, true),
        (vec!["--assistant".to_string(), project.clone()], true, true),
        (vec!["--assistant".to_string()], true, false),
    ];
    for (arguments, assistant, names_project) in workspaces {
        let command = resume_command_for_stored_session(
            &project,
            "resume-test",
            "/tmp/burin latest",
            &arguments,
        )
        .expect("retained session");
        #[cfg(windows)]
        assert!(command.contains("--continue 'resume-test'"), "{command}");
        #[cfg(not(windows))]
        {
            let argv = shlex::split(&command).expect("valid shell command");
            assert_eq!(argv[0], "/tmp/burin latest");
            let parsed =
                parse_startup_args(argv.into_iter().skip(1)).expect("valid resume arguments");
            assert_eq!(parsed.assistant, assistant);
            assert_eq!(
                parsed.project_root.as_deref(),
                names_project.then(|| std::path::Path::new(&project))
            );
            let startup =
                startup_options_from_parsed(parsed, &project).expect("retained resume session");
            assert_eq!(
                startup.session,
                StartupSessionRequest::Load {
                    session_id: "resume-test".into()
                }
            );
        }
    }
    assert!(resume_command_for_stored_session(
        &project,
        "missing",
        "burin",
        std::slice::from_ref(&project)
    )
    .is_none());
    let unused = burin_tui_util::conversation_store::InteractiveConversationSeed {
        session_id: "unused",
        ..seed
    };
    burin_tui_util::conversation_store::persist_interactive_session_open(&project, &unused)
        .unwrap();
    burin_tui_util::conversation_store::close_unused_interactive_session(&project, "unused")
        .unwrap();
    assert!(resume_command_for_stored_session(
        &project,
        "unused",
        "burin",
        std::slice::from_ref(&project)
    )
    .is_none());
}

#[test]
fn powershell_resume_command_quotes_paths_and_apostrophes() {
    let command = powershell_resume_command(
        r"C:\Program Files\Burin\burin.exe",
        &[r"C:\Ken's project".to_string()],
        "session-id",
    );
    assert_eq!(
        command,
        r"& 'C:\Program Files\Burin\burin.exe' 'C:\Ken''s project' --continue 'session-id'"
    );
    assert_eq!(
        powershell_resume_command("burin.exe", &["--assistant".to_string()], "session-id"),
        "& 'burin.exe' '--assistant' --continue 'session-id'"
    );
}

struct ReleaseWorker(Arc<BlockedWork>);

impl Drop for ReleaseWorker {
    fn drop(&mut self) {
        self.0.release();
    }
}

async fn held_retirement_then_quit(second_ctrl_c: bool) {
    let root = tempfile::tempdir().unwrap();
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_TESTING",
        "BURIN_WORKSPACE_TRUST_PATH",
        "HARN_STATE_DIR",
    ]);
    env.set("BURIN_HOME", root.path().join("home"));
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", root.path().join("trust.json"));
    env.set("HARN_STATE_DIR", root.path().join("state"));
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let project_text = project.to_string_lossy().into_owned();
    let config_path = root.path().join("home/config.json");
    assert_eq!(privacy_profile::load_from_path(&config_path).unwrap(), None);

    let blocked = BlockedWork::new();
    let release_worker = ReleaseWorker(blocked.clone());
    let worker = blocked.clone();
    let (done_tx, done_rx) = tokio::sync::oneshot::channel();
    let handle = std::thread::spawn(move || {
        worker.enter_and_block();
        let _ = done_tx.send(());
        Ok(())
    });
    blocked.await_entry();
    let (transport, mut requests) = ChannelTransport::for_test();
    let transport = transport.with_test_engine(handle);
    let (_frames_tx, frames) = mpsc::unbounded_channel();
    let live_session = LiveHarnSession {
        transport: Box::new(transport),
        privacy: None,
        model_children: None,
        frames,
        startup: live_session::SessionStartup {
            github_login_can_be_offered: false,
            session_id: "held-privacy-quit".into(),
            load_session_supported: true,
            image_input_supported: false,
            restore_result: None,
            replay_events: vec![],
            active_prompt: false,
            parent_session_id: None,
        },
    };
    let transport_config = TransportStartupConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Off,
        acp: None,
        // A replacement would fail, rather than accidentally start a live model.
        pipeline: Some(
            root.path()
                .join("must-not-start.harn")
                .to_string_lossy()
                .into(),
        ),
        budget: BudgetConfig::default(),
        project_root: project_text.clone(),
    };
    let startup = InteractiveStartup {
        resume_arguments: vec![project_text.clone()],
        offers_folder_consent: false,
        offline_demo: None,
        first_use_warm_allowed: false,
        local_model_notice: None,
        model_suggestion: None,
        grounding: StartupGrounding::default(),
        spend_limits: SpendLimits::default(),
        spend_ceiling_source: Default::default(),
        color_profile: burin_tui_render::ColorProfile::TrueColor,
        mouse_capture: false,
        mouse_available: false,
        continue_notice: None,
        runtime_stderr_degraded: None,
        first_run_hosted_credential: false,
        first_run_asks_destination: false,
        awaits_folder_keys: false,
    };
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    let key = |code, modifiers| {
        key_tx
            .send(AppInput::Key(KeyEvent::new(code, modifiers)))
            .unwrap();
    };
    let mut phase = 0;
    let mut lock = None;
    let mut quit_drawn = false;
    let exit = tokio::time::timeout(
        Duration::from_secs(15),
        run_ui_with_input(
            transport_config,
            live_session,
            BurinHostResponder::new(&project),
            startup,
            key_rx,
            Arc::new(AtomicBool::new(false)),
            |app| {
                match phase {
                    0 => {
                        // Close an optional startup guide and type the real command.
                        key(KeyCode::Esc, KeyModifiers::NONE);
                        for c in "/setup privacy".chars() {
                            key(KeyCode::Char(c), KeyModifiers::NONE);
                        }
                        key(KeyCode::Enter, KeyModifiers::NONE);
                        phase = 1;
                    }
                    1 if app.ui.overlay() == Overlay::Settings => {
                        assert_eq!(
                            app.overlay_data.settings.focused_id(),
                            Some(burin_tui_app::core::SettingsFieldId::InferenceDestination)
                        );
                        key(KeyCode::Right, KeyModifiers::NONE);
                        phase = 2;
                    }
                    2 if app.notice_text().is_some_and(|text| {
                        text.starts_with("The previous runtime has not stopped.")
                    }) =>
                    {
                        blocked.assert_unfinished("retirement timed out with the same worker held");
                        assert!(app.pending_privacy_edit.is_some());
                        assert_eq!(privacy_profile::load_from_path(&config_path).unwrap(), None);
                        // Hold the actual exit store, so the exit cannot finish
                        // before either its budget or the second Ctrl+C fires.
                        let database =
                            burin_tui_util::session_catalog::canonical_session_store_path(
                                &project_text,
                            );
                        let store = rusqlite::Connection::open(database).unwrap();
                        store.execute_batch("BEGIN EXCLUSIVE").unwrap();
                        let seeds: i64 = store
                            .query_row(
                                "SELECT COUNT(*) FROM sessions WHERE id = 'held-privacy-quit'",
                                [],
                                |row| row.get(0),
                            )
                            .unwrap();
                        assert_eq!(seeds, 1, "the exit must have a real launch seed to remove");
                        lock = Some(store);
                        key(KeyCode::Char('c'), KeyModifiers::CONTROL);
                        if second_ctrl_c {
                            key(KeyCode::Char('c'), KeyModifiers::CONTROL);
                        }
                        phase = 3;
                    }
                    _ => {}
                }
                if app.should_quit {
                    assert!(app.pending_privacy_edit.is_none());
                    assert!(!app.restart_harn_requested);
                    assert_eq!(
                        app.notice_text(),
                        Some(burin_tui_app::core::QUITTING_NOTICE)
                    );
                    quit_drawn = true;
                }
                Ok(())
            },
        ),
    )
    .await
    .expect("outer controller must terminate")
    .expect("run UI");
    assert_eq!(
        phase, 3,
        "real retirement timeout must be reached before Quit"
    );
    assert!(
        quit_drawn,
        "accepted Quit must reach the final rendered frame"
    );
    match (second_ctrl_c, exit) {
        (true, UiExit::Forced)
        | (
            false,
            UiExit::Finished {
                skipped: Some(_), ..
            },
        ) => {}
        _ => panic!("outer loop did not take the intended bounded exit decision"),
    }
    blocked.assert_unfinished("exit must not wait for engine quiescence");
    assert_eq!(privacy_profile::load_from_path(&config_path).unwrap(), None);
    while let Ok(request) = requests.try_recv() {
        assert!(!matches!(
            request["method"].as_str(),
            Some("session/new" | "session/load" | "session/prompt")
        ));
    }
    lock.take().unwrap().execute_batch("ROLLBACK").unwrap();
    drop(release_worker);
    done_rx.await.unwrap();
}

#[tokio::test(flavor = "current_thread")]
async fn held_privacy_retirement_reaches_outer_quit_budget() {
    held_retirement_then_quit(false).await;
}

#[tokio::test(flavor = "current_thread")]
async fn held_privacy_retirement_reaches_outer_second_ctrl_c() {
    held_retirement_then_quit(true).await;
}
