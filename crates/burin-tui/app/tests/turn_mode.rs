//! The mode on screen is the mode a turn runs in: what the app sends with the
//! turn, and what the turn may then do. Real app, engine and pipeline, with a
//! scripted model and a made-up project.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use burin_tui_app::core::{run_core_with_mode, App, AppInput};
use burin_tui_engine::{
    bring_up, inherited_session_environment, BringUpConfig, ChannelTransport, EngineConfig,
    HostResponder, HostResponse, StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use burin_tui_permissions::permission_policy::approval_rung;
use burin_tui_util::session_config::MidTurnDelivery;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

mod common;

burin_tui_engine::process_guardian_test_fixture!();

/// The host, writing down the task and mode of each `pipeline_input` it gives.
struct Recorder {
    host: BurinHostResponder,
    sent: Arc<Mutex<Vec<(String, Value)>>>,
}

impl HostResponder for Recorder {
    fn respond(&self, method: &str, params: &Value) -> HostResponse {
        let answer = self.host.respond(method, params);
        if let HostResponse::Ok(input) = &answer {
            if params["name"] == "runtime.pipeline_input" {
                let task = input["task"].as_str().unwrap_or_default().to_string();
                let sent = (task, input["chat_mode"].clone());
                self.sent.lock().unwrap().push(sent);
            }
        }
        answer
    }

    fn take_result(&self) -> Option<Value> {
        self.host.take_result()
    }

    fn session_additional_directories(&self) -> Vec<String> {
        self.host.session_additional_directories()
    }
}

/// What a job's turn ran in and did.
#[derive(Debug, PartialEq)]
struct Outcome {
    modes: Vec<Value>,
    command_ran: bool,
    file_edited: bool,
}

struct Chat {
    app: App,
    host: Arc<Recorder>,
    transport: ChannelTransport,
    frames: UnboundedReceiver<String>,
    project: PathBuf,
    questions: Vec<String>,
    _env: burin_tui_util::test_env::EnvGuard,
    _folder: tempfile::TempDir,
}

fn job(number: usize) -> String {
    format!("Do job {number}.")
}

/// The model runs a command and edits a file for each job. A job's answers
/// need its own words, so what one turn leaves over can't shift the next.
fn answers(jobs: usize, slow: &str) -> Vec<Value> {
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
    ];
    for number in (1..=jobs).rev() {
        let calls = [
            json!({"name": "run", "arguments": {"command": format!("touch made-{number}{slow}")}}),
            json!({"name": "edit", "arguments": {
                "action": "exact_patch", "path": format!("notes-{number}.txt"),
                "old_string": "before", "new_string": "after"
            }}),
        ];
        for (index, call) in calls.into_iter().enumerate() {
            rows.push(json!({
                "id": format!("job-{number}-{index}"), "scope": "agent.main", "consume": "once",
                "match": format!("*{}*", job(number)), "tool_calls": [call]
            }));
        }
        rows.push(json!({
            "id": format!("job-{number}-done"), "scope": "agent.main", "consume": "sticky",
            "match": format!("*{}*", job(number)), "text": "Done.\n\n<done>##DONE##</done>"
        }));
    }
    rows.extend(common::completion_judge_done_rows("The job is done."));
    rows
}

impl Chat {
    /// `slow` is what the command of every job does after making its file.
    async fn open(jobs: usize, slow: &str, approval: &str) -> Self {
        let env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_HOME",
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_SKIP_KEYCHAIN",
            "HARN_STATE_DIR",
            "HARN_PROJECT_ROOT",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
        ]);
        let folder = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let base = folder.path().canonicalize().unwrap();
        let project = base.join("project");
        std::fs::create_dir_all(&project).unwrap();
        for number in 1..=jobs {
            std::fs::write(project.join(format!("notes-{number}.txt")), "before\n").unwrap();
        }
        let home = common::provision_hermetic_burin_home(&project);
        env.set("BURIN_HOME", &home);
        env.set("BURIN_TUI_CONFIG_DIR", &home);
        env.set("BURIN_SKIP_KEYCHAIN", "1");
        env.set("HARN_STATE_DIR", project.join(".harn"));
        env.set("HARN_PROJECT_ROOT", &project);
        env.set("HARN_LLM_PROVIDER", "anthropic");
        env.set("HARN_LLM_MODEL", "claude-haiku-5-5");
        let privacy =
            json!({"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": false}});
        std::fs::write(home.join("config.json"), privacy.to_string()).unwrap();
        let mock = base.join("answers.jsonl");
        let rows: Vec<String> = answers(jobs, slow).iter().map(Value::to_string).collect();
        std::fs::write(&mock, rows.join("\n") + "\n").unwrap();

        let root = project.to_string_lossy().into_owned();
        let config = EngineConfig {
            llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock),
            ..EngineConfig::default()
        }
        .with_project_root(&root)
        .without_provider_credentials();
        let pipeline = common::bundled_pipelines_dir().join("mode/auto.harn");
        let mut transport = ChannelTransport::spawn_with_config(
            Some(pipeline.to_string_lossy().into_owned()),
            config,
        )
        .expect("engine");
        let mut frames = transport.take_frames().expect("frames");
        let host = BurinHostResponder::with_config(
            &project,
            HostConfig {
                permission_policy: PermissionPolicy::NeedsUi(
                    burin_tui_protocol::permission_cancelled_outcome(),
                ),
                interactive_user_present: true,
                hermetic_context: true,
                ..HostConfig::default()
            },
        );
        let opened = bring_up(
            &transport,
            &mut frames,
            &host,
            &root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: Some("anthropic:claude-haiku-5-5".into()),
                set_mode: Some("code".into()),
                environment_policy: Some(inherited_session_environment()),
            },
        )
        .await
        .expect("session");
        host.set_agent_session_id(Some(opened.session_id.clone()));
        let mut app = App::new_with_project_root(&root);
        app.session_id = Some(opened.session_id);
        app.host_session_controls = host.session_controls();
        app.set_approval_rung(approval_rung(approval).expect("an approval setting"));
        let sent = Arc::default();
        Chat {
            app,
            host: Arc::new(Recorder { host, sent }),
            transport,
            frames,
            project,
            questions: Vec::new(),
            _env: env,
            _folder: folder,
        }
    }

    /// Type `first`, type `during` while the first job's command runs, and
    /// return once job `last` is over. Every question is declined.
    async fn type_lines(&mut self, first: &[&str], during: &[&str], last: usize) {
        fn press(keys: &tokio::sync::mpsc::UnboundedSender<AppInput>, code: KeyCode) {
            let _ = keys.send(AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE)));
        }
        let type_line = |keys: &tokio::sync::mpsc::UnboundedSender<AppInput>, line: &str| {
            if line == "shift+tab" {
                let key = KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT);
                let _ = keys.send(AppInput::Key(key));
                return;
            }
            line.chars().for_each(|key| press(keys, KeyCode::Char(key)));
            press(keys, KeyCode::Enter);
        };
        let (keys, mut input) = tokio::sync::mpsc::unbounded_channel();
        first.iter().for_each(|line| type_line(&keys, line));
        let (mut keys, mut during) = (Some(keys), Some(during));
        let (sent, made) = (Arc::clone(&self.host.sent), self.project.join("made-1"));
        let (questions, mut asked) = (&mut self.questions, None);
        let render = |app: &App| {
            let Some(open) = keys.as_ref() else {
                return Ok(());
            };
            if let Some(question) = &app.approval {
                if asked.as_ref() != Some(&question.wire_id) {
                    asked = Some(question.wire_id.clone());
                    questions.push(question.request.action_summary.clone());
                    // A card takes no key in its first half second.
                    let keys = open.clone();
                    tokio::spawn(async move {
                        tokio::time::sleep(Duration::from_secs(1)).await;
                        press(&keys, KeyCode::Esc);
                    });
                }
            }
            if during.is_some_and(|lines| !lines.is_empty()) && made.exists() {
                let lines = during.take().unwrap_or_default();
                lines.iter().for_each(|line| type_line(open, line));
            }
            let started = sent
                .lock()
                .unwrap()
                .iter()
                .any(|(task, _)| *task == job(last));
            if started && !app.turn_in_flight() {
                keys = None;
            }
            Ok(())
        };
        let over = tokio::time::timeout(
            Duration::from_secs(120),
            run_core_with_mode(
                &mut self.app,
                &self.transport,
                &mut input,
                &mut self.frames,
                &burin_tui_input::KeyMap::defaults(),
                Arc::clone(&self.host),
                true,
                render,
            ),
        )
        .await;
        assert!(over.is_ok(), "job {last} didn't end: {}", self.record());
        over.unwrap().expect("the app's loop");
    }

    /// Everything the chat's turns did, for a failure's message.
    fn record(&self) -> String {
        let calls: Vec<String> = self
            .app
            .timeline
            .tool_calls()
            .map(|call| format!("{} {:?} {:?}", call.name, call.status, call.output_preview))
            .collect();
        let sent = self.host.sent.lock().unwrap();
        format!("{sent:?}\n{calls:#?}\n{:#?}", self.questions)
    }

    fn outcome(&self, number: usize) -> Outcome {
        let mut modes: Vec<Value> = Vec::new();
        for (task, mode) in self.host.sent.lock().unwrap().iter() {
            if *task == job(number) && !modes.contains(mode) {
                modes.push(mode.clone());
            }
        }
        let notes = self.project.join(format!("notes-{number}.txt"));
        Outcome {
            modes,
            command_ran: self.project.join(format!("made-{number}")).exists(),
            file_edited: read(&notes).contains("after"),
        }
    }
}

fn read(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap()
}

/// Only Agent changes anything.
fn expected(mode: &str) -> Outcome {
    let works = mode == "agent";
    Outcome {
        modes: vec![json!(mode)],
        command_ran: works,
        file_edited: works,
    }
}

fn run(test: impl std::future::Future<Output = ()>) {
    let _process_lane = common::acquire_headless_process_lane();
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(test);
}

#[test]
fn a_turn_runs_in_the_mode_chosen_by_command_or_key() {
    let turns = [
        (None, "agent"),
        (Some("/mode plan"), "plan"),
        (Some("shift+tab"), "ask"),
        (Some("shift+tab"), "architect"),
        (Some("shift+tab"), "agent"),
        (Some("/ask"), "ask"),
        (Some("/mode agent"), "agent"),
    ];
    run(async {
        let mut chat = Chat::open(turns.len(), "", "never").await;
        for (index, (choice, mode)) in turns.into_iter().enumerate() {
            let number = index + 1;
            let job = job(number);
            let lines: Vec<&str> = choice.into_iter().chain([job.as_str()]).collect();
            chat.type_lines(&lines, &[], number).await;
            assert_eq!(chat.app.runtime.mode().as_str(), mode);
            assert_eq!(chat.outcome(number), expected(mode), "job {number}");
        }
        chat.transport.shutdown().unwrap();
    });
}

/// The running turn keeps its mode; the message opens a turn in its own.
#[test]
fn a_message_sent_during_a_turn_takes_the_mode_it_was_sent_in() {
    let second = job(2);
    for (delivery, during) in [
        (MidTurnDelivery::Steer, vec!["/mode plan", &second]),
        (
            MidTurnDelivery::Queue,
            vec!["/mode plan", &second, "/mode agent"],
        ),
    ] {
        run(async {
            let mut chat = Chat::open(2, " && sleep 4", "never").await;
            chat.app.mid_turn_delivery = delivery;
            chat.type_lines(&[&job(1)], &during, 2).await;
            assert_eq!(chat.outcome(1).modes, [json!("agent")], "{delivery:?}");
            assert_eq!(chat.outcome(2), expected("plan"), "{delivery:?}");
            // The steer stopped the first turn; the queued message let it end.
            let first_ended = delivery == MidTurnDelivery::Queue;
            assert_eq!(chat.outcome(1).file_edited, first_ended, "{delivery:?}");
            chat.transport.shutdown().unwrap();
        });
    }
}

/// Plan refuses without a question; Agent asks twice, and each no holds.
#[test]
fn a_mode_holds_when_every_change_needs_a_yes() {
    run(async {
        let mut chat = Chat::open(2, "", "prompt").await;
        chat.type_lines(&["/mode plan", &job(1)], &[], 1).await;
        assert_eq!(chat.outcome(1), expected("plan"));
        assert!(chat.questions.is_empty(), "{}", chat.record());
        chat.type_lines(&["/mode agent", &job(2)], &[], 2).await;
        let declined = Outcome {
            modes: vec![json!("agent")],
            command_ran: false,
            file_edited: false,
        };
        assert_eq!(chat.questions.len(), 2, "{}", chat.record());
        assert_eq!(chat.outcome(2), declined, "{}", chat.record());
        chat.transport.shutdown().unwrap();
    });
}
