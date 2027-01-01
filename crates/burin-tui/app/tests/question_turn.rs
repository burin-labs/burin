//! A question inside a whole turn of the product pipeline with a replayed
//! model: what the person does on the card decides what the model does next.

mod common;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{run_core_with_mode, App, AppInput};
use burin_tui_engine::{
    bring_up, inherited_session_environment, BringUpConfig, ChannelTransport, EngineConfig,
    StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use burin_tui_input::KeyMap;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc::unbounded_channel;

const PROMPT: &str = "Ask me which colour to use, then name it. Do not edit files.";

fn type_text(text: &str) -> impl Iterator<Item = KeyCode> + '_ {
    text.chars().map(KeyCode::Char)
}

/// One turn in a new session. Returns how many questions were shown and every
/// message on screen.
async fn turn(answer: Vec<KeyCode>) -> (usize, String) {
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let project = tempfile::tempdir().expect("private project");
    let home = tempfile::tempdir().expect("private home");
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("HARN_STATE_DIR", project.path().join(".harn"));
    env.set("HARN_PROJECT_ROOT", project.path());
    env.set("HARN_LLM_PROVIDER", "anthropic");
    env.set("HARN_LLM_MODEL", "claude-haiku-5-5");
    std::fs::write(
        home.path().join("config.json"),
        json!({"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": false}})
            .to_string(),
    )
    .expect("private consent fixture");

    let say = |id: &str, matches: &str, text: &str| {
        json!({
            "id": id, "scope": "agent.main", "consume": "sticky", "match": matches,
            "text": format!("{text}\n\n<done>##DONE##</done>")
        })
    };
    let rows = common::with_completion_judge(
        [
            common::mock_header(),
            json!({"id": "aux", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
            json!({
                "id": "ask", "scope": "agent.main", "consume": "once", "match": "*",
                "tool_calls": [{"name": "ask_user", "arguments": {
                    "question": "Which colour?", "options": ["red", "blue"]
                }}]
            }),
            say("teal", "*teal*", "Going with the colour you typed."),
            say(
                "closed",
                "*closed the question without an answer*",
                "Stopping here until you choose.",
            ),
            say("other", "*", "Nothing I recognise came back."),
        ],
        "The person's answer was respected.",
    );
    let mock = project.path().join("reply.jsonl");
    let fixture: Vec<_> = rows.iter().map(Value::to_string).collect();
    std::fs::write(&mock, fixture.join("\n") + "\n").expect("replies");

    let root = project.path().to_string_lossy().into_owned();
    let pipeline = common::bundled_pipelines_dir().join("mode/auto.harn");
    let config = EngineConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock),
        ..EngineConfig::default()
    }
    .with_project_root(&root)
    .without_provider_credentials();
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline.to_string_lossy().into_owned()), config)
            .expect("real engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = Arc::new(BurinHostResponder::with_config(
        project.path(),
        HostConfig {
            permission_policy: PermissionPolicy::AutoApprove,
            interactive_user_present: true,
            hermetic_context: true,
            ..HostConfig::default()
        },
    ));
    let opened = bring_up(
        &transport,
        &mut frames,
        responder.as_ref(),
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
    responder.set_agent_session_id(Some(opened.session_id.clone()));
    let mut app = App::new_with_project_root(&root);
    app.session_id = Some(opened.session_id);
    app.host_session_controls = responder.session_controls();

    let (keys, mut input) = unbounded_channel();
    let press = |keys: &tokio::sync::mpsc::UnboundedSender<AppInput>, code| {
        let _ = keys.send(AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE)));
    };
    for code in type_text(PROMPT).chain([KeyCode::Enter]) {
        press(&keys, code);
    }
    let mut keys = Some(keys);
    let mut questions = 0;
    tokio::time::timeout(
        Duration::from_secs(120),
        run_core_with_mode(
            &mut app,
            &transport,
            &mut input,
            &mut frames,
            &KeyMap::defaults(),
            Arc::clone(&responder),
            true,
            |app| {
                if app.approval.is_some() {
                    if let Some(keys) = keys.take() {
                        questions += 1;
                        let answer = answer.clone();
                        // The card ignores keys for its first half second.
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_millis(700)).await;
                            answer.into_iter().for_each(|code| press(&keys, code));
                        });
                    }
                }
                Ok(())
            },
        ),
    )
    .await
    .expect("the turn settles")
    .expect("interactive turn");
    let text: Vec<_> = app
        .timeline
        .messages()
        .map(|message| message.text.to_string())
        .collect();
    transport.shutdown().expect("engine shutdown");
    (questions, text.join("\n"))
}

#[test]
fn the_answer_to_a_question_decides_what_the_model_does_next() {
    let _process_lane = common::acquire_headless_process_lane();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("runtime");
    let typed = type_text("teal").chain([KeyCode::Enter]).collect();
    for (keys, expected) in [
        (typed, "Going with the colour you typed."),
        (vec![KeyCode::Esc], "Stopping here until you choose."),
    ] {
        let (questions, messages) = runtime.block_on(turn(keys));
        assert_eq!(questions, 1, "{messages}");
        assert!(messages.contains(expected), "{messages}");
        assert!(!messages.contains("Nothing I recognise"), "{messages}");
    }
}
