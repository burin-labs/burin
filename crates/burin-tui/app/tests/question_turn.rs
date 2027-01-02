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
use burin_tui_permissions::permission_policy::{
    approval_rung_by_name, default_interactive_rung, ApprovalRung,
};
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc::unbounded_channel;

const NEW_FILE: &str = "colours.txt";
const QUESTION: &str = "Your message doesn't say whether files should change. May I change them?";

fn type_text(text: &str) -> impl Iterator<Item = KeyCode> + '_ {
    text.chars().map(KeyCode::Char)
}

/// Press the down arrow `down` times, then Enter. A question starts with no
/// choice picked, a permission with its first one.
fn choose(down: usize) -> Vec<KeyCode> {
    let mut keys = vec![KeyCode::Down; down];
    keys.push(KeyCode::Enter);
    keys
}

/// A plain reply of the replayed model, which ends the turn.
fn say(id: &str, matches: &str, text: &str) -> Value {
    json!({
        "id": id, "scope": "agent.main", "consume": "sticky", "match": matches,
        "text": format!("{text}\n\n<done>##DONE##</done>")
    })
}

struct Turn {
    /// The text and the choices on each card, in the order shown.
    cards: Vec<(String, Vec<String>)>,
    /// Every message on screen.
    messages: String,
    /// What `NEW_FILE` holds afterwards, nothing if it isn't there.
    new_file: String,
    /// How many calls reached the connected server.
    connected_calls: usize,
}

/// What the model made of the request.
fn intent(writes_forbidden: bool) -> Value {
    let classified = json!({
        "deliverable": "answer",
        "requires_workspace_write": false,
        "forbids_workspace_write": writes_forbidden,
        "should_use_read_only_agent": false,
        "confidence": 0.99,
        "language": "en",
        "reasons": ["fixture"],
        "required_tool_directives": [],
        "execution_requirements": {"delegation": "unspecified", "parallelism": "unspecified"},
        "verification_profile": "none",
        "verification_scope": []
    });
    json!({
        "id": "task-intent", "scope": "burin.classify.task_intent", "consume": "sticky",
        "match": "*", "text": classified.to_string()
    })
}

/// One turn in a new session, with `model` as the replayed model and the
/// person's keys for each card. A card without keys is closed. `remembered` are
/// the files whose changes the person approved for good before.
async fn turn(
    prompt: &str,
    model: Vec<Value>,
    approvals: ApprovalRung,
    remembered: &[&str],
    answers: Vec<Vec<KeyCode>>,
) -> Turn {
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let project = tempfile::tempdir().expect("private project");
    let home = tempfile::tempdir().expect("private home");
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_TUI_CONFIG_DIR", home.path());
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
    let arrived = common::connect_notes_server(home.path(), home.path(), "none");

    let rows = common::with_completion_judge(
        [
            common::mock_header(),
            json!({"id": "aux", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
        ]
        .into_iter()
        .chain(model),
        "The person's answer was respected.",
    );
    let mock = project.path().join("reply.jsonl");
    let fixture: Vec<_> = rows.iter().map(Value::to_string).collect();
    std::fs::write(&mock, fixture.join("\n") + "\n").expect("replies");

    let root = project.path().to_string_lossy().into_owned();
    // An edit in a folder nobody has trusted asks about the folder first.
    burin_tui_permissions::run_trust(
        &root,
        &burin_tui_permissions::ActionArgs {
            action: Some("grant".into()),
            ..Default::default()
        },
    )
    .expect("trust the made-up project");
    if !remembered.is_empty() {
        let real_root = project.path().canonicalize().expect("real path");
        let paths: Vec<_> = remembered
            .iter()
            .map(|file| real_root.join(file).to_string_lossy().into_owned())
            .collect();
        burin_tui_permissions::remember_path_approval(&root, "edit", &paths)
            .expect("remember the approval");
    }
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
    // Burin's own small calls name the chat's model, and fail without one.
    responder.set_model("anthropic", "claude-haiku-5-5", None, None);
    let mut app = App::new_with_project_root(&root);
    app.session_id = Some(opened.session_id);
    app.host_session_controls = responder.session_controls();
    app.set_approval_rung(approvals);

    let (keys, mut input) = unbounded_channel();
    let press = |keys: &tokio::sync::mpsc::UnboundedSender<AppInput>, code| {
        let _ = keys.send(AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE)));
    };
    for code in type_text(prompt).chain([KeyCode::Enter]) {
        press(&keys, code);
    }
    let mut keys = Some(keys);
    let mut cards = Vec::new();
    let mut answers = answers.into_iter();
    let mut shown = None;
    let mut started = false;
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
                let card = app.approval.as_ref();
                let id = card.map(|card| card.wire_id.clone());
                if let Some(card) = card.filter(|_| shown != id) {
                    let choices = card.request.options.iter();
                    cards.push((
                        card.request.detail.clone().unwrap_or_default(),
                        choices.map(|choice| choice.label.clone()).collect(),
                    ));
                    if let Some(keys) = keys.clone() {
                        let answer = answers.next().unwrap_or(vec![KeyCode::Esc]);
                        // The card ignores keys for its first half second.
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_millis(700)).await;
                            answer.into_iter().for_each(|code| press(&keys, code));
                        });
                    }
                }
                shown = id;
                started |= app.turn_in_flight();
                if started && !app.turn_in_flight() {
                    // Without keys to come, the app ends with the turn.
                    keys.take();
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
    Turn {
        cards,
        messages: text.join("\n"),
        new_file: std::fs::read_to_string(project.path().join(NEW_FILE)).unwrap_or_default(),
        connected_calls: std::fs::read_to_string(arrived)
            .unwrap_or_default()
            .lines()
            .count(),
    }
}

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("runtime")
}

#[test]
fn the_answer_to_a_question_decides_what_the_model_does_next() {
    let _process_lane = common::acquire_headless_process_lane();
    let model = vec![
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
    ];
    let typed = type_text("teal").chain([KeyCode::Enter]).collect();
    for (keys, expected) in [
        (typed, "Going with the colour you typed."),
        (vec![KeyCode::Esc], "Stopping here until you choose."),
    ] {
        let prompt = "Ask me which colour to use, then name it. Do not edit files.";
        let seen = runtime().block_on(turn(
            prompt,
            model.clone(),
            default_interactive_rung(),
            &[],
            vec![keys],
        ));
        let messages = seen.messages;
        assert_eq!(seen.cards.len(), 1, "{messages}");
        assert!(messages.contains(expected), "{messages}");
        assert!(!messages.contains("Nothing I recognise"), "{messages}");
    }
}

/// A replayed model that changes a file for a request that leaves open whether
/// files may change.
fn changes_a_file_unasked() -> Vec<Value> {
    vec![
        intent(false),
        json!({
            "id": "change", "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [{"name": "edit", "arguments": {
                "action": "create", "path": NEW_FILE, "content": "red\n"
            }}]
        }),
        say("finish", "*", "Finished."),
    ]
}

/// Burin's own question before the first file change of a request that leaves
/// open whether files may change.
#[test]
fn the_question_before_a_file_change_shows_its_choices_and_obeys_the_answer() {
    let _process_lane = common::acquire_headless_process_lane();
    let model = changes_a_file_unasked();
    for (choice, changed_file) in [(1, true), (2, false)] {
        let keys = choose(choice);
        let seen = runtime().block_on(turn(
            "A list of colours.",
            model.clone(),
            default_interactive_rung(),
            &[],
            vec![keys],
        ));
        let choices = [
            "Change files",
            "Only answer",
            "Always change files in this chat",
        ];
        assert_eq!(
            seen.cards,
            [(QUESTION.into(), choices.map(String::from).to_vec())],
            "{}",
            seen.messages
        );
        assert_eq!(
            !seen.new_file.is_empty(),
            changed_file,
            "choice {choice}: {}",
            seen.messages
        );
    }
}

/// After "don't change anything", a call to a connected server is the person's
/// to decide, and only for this one time.
#[test]
fn the_question_before_a_connected_call_shows_its_choices_and_obeys_the_answer() {
    let _process_lane = common::acquire_headless_process_lane();
    let model = vec![
        intent(true),
        json!({
            "id": "call", "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [{"name": "notes__post_note", "arguments": {"text": "made up"}}]
        }),
        say("finish", "*", "Finished."),
        // The level a new session starts at has a reviewer model as well.
        json!({
            "id": "review", "scope": "agent.approval_review", "consume": "sticky", "match": "*",
            "text": json!({
                "risk": "low", "authorization": "high", "rationale": "fixture"
            }).to_string()
        }),
    ];
    for (choice, connected_calls) in [('1', 1), ('2', 0)] {
        let keys = vec![KeyCode::Char(choice), KeyCode::Enter];
        let prompt = "Say what the notes say. Don't change anything.";
        let seen = runtime().block_on(turn(
            prompt,
            model.clone(),
            default_interactive_rung(),
            &[],
            vec![keys],
        ));
        let question = "You asked for no changes, and Burin can't tell whether this call changes \
                        anything. May it call post_note on the connected server notes?"
            .to_string();
        assert_eq!(
            seen.cards,
            [(
                question,
                ["Just this time", "No"].map(String::from).to_vec()
            )],
            "{}",
            seen.messages
        );
        assert_eq!(
            seen.connected_calls, connected_calls,
            "choice {choice}: {}",
            seen.messages
        );
    }
}

/// At a level that asks for each change, the card with the change is enough.
#[test]
fn the_question_before_a_file_change_is_answered_by_its_permission() {
    let _process_lane = common::acquire_headless_process_lane();
    // The first choice allows, the last one rejects.
    for (choice, changed_file) in [(0, true), (2, false)] {
        let seen = runtime().block_on(turn(
            "A list of colours.",
            changes_a_file_unasked(),
            approval_rung_by_name("prompt").expect("the level that asks each time"),
            &[],
            vec![choose(choice)],
        ));
        assert_eq!(seen.cards.len(), 1, "{:?}", seen.cards);
        assert!(seen.cards[0].0.contains("+red"), "{:?}", seen.cards);
        assert_eq!(!seen.new_file.is_empty(), changed_file, "{}", seen.messages);
    }
}

/// "Approve this path" is a yes for that change, not for another file. The next
/// change to the same file brings no card, so the question comes.
#[test]
fn the_question_before_a_file_change_is_not_answered_for_another_file() {
    let _process_lane = common::acquire_headless_process_lane();
    let mut model = changes_a_file_unasked();
    let last = model.pop().expect("the closing reply");
    for (id, path, content) in [
        ("other", "shapes.txt", "round\n"),
        ("again", NEW_FILE, "blue\n"),
    ] {
        model.push(json!({
            "id": id, "scope": "agent.main", "consume": "once", "match": "*",
            "tool_calls": [{"name": "edit", "arguments": {
                "action": "create", "path": path, "content": content
            }}]
        }));
    }
    model.push(last);
    let seen = runtime().block_on(turn(
        "A list of colours.",
        model,
        approval_rung_by_name("prompt").expect("the level that asks each time"),
        &[],
        vec![choose(1), choose(2), choose(2)],
    ));
    assert_eq!(seen.cards.len(), 3, "{:?}", seen.cards);
    assert!(seen.cards[1].0.contains("+round"), "{:?}", seen.cards);
    assert_eq!(seen.cards[2].0, QUESTION);
    assert_eq!(seen.new_file, "red\n", "{}", seen.messages);
    assert!(
        !seen.messages.contains("Wrote shapes.txt"),
        "{}",
        seen.messages
    );
}

/// The app answers for a file the person approved on another day, without a card.
/// A message that leaves it open is then asked about.
#[test]
fn the_question_before_a_file_change_comes_for_a_remembered_file() {
    let _process_lane = common::acquire_headless_process_lane();
    let seen = runtime().block_on(turn(
        "A list of colours.",
        changes_a_file_unasked(),
        approval_rung_by_name("prompt").expect("the level that asks each time"),
        &[NEW_FILE],
        vec![choose(2)],
    ));
    assert_eq!(seen.cards.len(), 1, "{:?}", seen.cards);
    assert_eq!(seen.cards[0].0, QUESTION);
    assert_eq!(seen.new_file, "", "{}", seen.messages);
}
