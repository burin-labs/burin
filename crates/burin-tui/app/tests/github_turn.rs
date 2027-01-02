//! An agent's own `gh` commands through a whole turn of the product: a local
//! stand-in model, a made-up `gh` and a made-up login the person has allowed.

#![cfg(unix)]

mod common;
#[allow(dead_code)] // Other tests check its receipts and failures.
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;
#[path = "../../engine/tests/support/stand_in_gh.rs"]
mod stand_in_gh;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{run_core_with_mode, App, AppInput};
use burin_tui_engine::{
    bring_up, AcpClientTransport, BringUpConfig, ChannelTransport, EngineConfig,
    StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use burin_tui_input::KeyMap;
use burin_tui_state::TimelineKind;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc::{unbounded_channel, UnboundedSender};

const READ: &str = "gh issue list";
const ALLOWED_WRITE: &str = "gh issue close 1";
const DENIED_WRITE: &str = "gh issue close 2";

struct Turn {
    /// The command on each card the person saw.
    cards: Vec<String>,
    /// What the model got back for each command.
    results: Vec<String>,
    messages: Vec<String>,
}

/// One turn in a new chat at the default approval level. The reviewing model
/// approves the read and turns both writes down, so the person decides. They
/// allow the first and deny the second.
async fn turn() -> Turn {
    let _provider_environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    // The guard below clears what it names.
    let host_path = std::env::var("PATH").unwrap_or_default();
    let env = EnvGuard::new(&[
        "PATH",
        "HOME",
        "HARN_HOME",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_HOME",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_CACHE_DISABLE",
        "BURIN_PIPELINE_DIR",
        "GROQ_API_KEY",
        "GROQ_BASE_URL",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "GH_TOKEN",
        "GITHUB_TOKEN",
    ]);
    let provider =
        reasoning_provider::Provider::start_with_runs(&[READ, ALLOWED_WRITE, DENIED_WRITE]);
    // Harn gives a login to nothing under the system's temporary folder.
    let workspace = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let [project, home, bin] =
        ["project", "home", "host-bin"].map(|name| workspace.path().join(name));
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(project.join("harn.toml"), "").unwrap();
    stand_in_gh::compile_stand_in(&bin, &workspace.path().join("reads"), &host_path);
    std::fs::write(
        home.join("config.json"),
        json!({
            "githubCliLogin": {"decision": "allowed"},
            "privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": false}
        })
        .to_string(),
    )
    .unwrap();
    let host_config = provider.host_config(workspace.path());
    _provider_environment.set("HARN_HOST_PROVIDERS_CONFIG", &host_config);
    _provider_environment.set("HARN_PROVIDERS_CONFIG", &host_config);
    env.set("PATH", format!("{}:{host_path}", bin.display()));
    env.set("HOME", &home);
    env.set("HARN_HOME", workspace.path().join("harn-home"));
    env.set("HARN_PROJECT_ROOT", &project);
    env.set("HARN_STATE_DIR", workspace.path().join("state"));
    env.set("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir());
    env.set("BURIN_HOME", &home);
    env.set("BURIN_TUI_CONFIG_DIR", &home);
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("BURIN_CACHE_DISABLE", "1");
    env.set("GROQ_API_KEY", "synthetic-loopback-fixture");
    env.set("GROQ_BASE_URL", format!("{}/groq/v1", provider.root()));
    env.set("HARN_LLM_PROVIDER", "groq");
    env.set("HARN_LLM_MODEL", "groq/openai/gpt-oss-120b");
    env.remove("GH_TOKEN");
    env.remove("GITHUB_TOKEN");

    let root = project.to_str().unwrap();
    burin_tui_permissions::run_trust(
        root,
        &burin_tui_permissions::ActionArgs {
            action: Some("grant".into()),
            ..Default::default()
        },
    )
    .unwrap();
    let responder = Arc::new(BurinHostResponder::with_config(
        &project,
        HostConfig {
            permission_policy: PermissionPolicy::NeedsUi(
                burin_tui_protocol::permission_cancelled_outcome(),
            ),
            interactive_user_present: true,
            hermetic_context: true,
            pipeline_input_overlay: serde_json::from_value(
                json!({"web": false, "needs_link": false}),
            )
            .unwrap(),
            ..HostConfig::default()
        },
    ));
    responder.set_model("groq", "groq/openai/gpt-oss-120b", None, None);
    let mut config = EngineConfig::default().with_project_root(&project);
    config.extra_trusted_github_cli_directory = Some(bin);
    burin_tui_engine::relax_sandbox_profile_for_host(&mut config.sandbox);
    let mut transport = ChannelTransport::spawn_with_config(
        Some(burin_tui_util::paths::resolve_pipeline(root)),
        config,
    )
    .expect("the product pipeline");
    let mut frames = transport.take_frames().unwrap();
    let opened = bring_up(
        &transport,
        &mut frames,
        responder.as_ref(),
        root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: None,
            set_mode: Some("code".into()),
            environment_policy: Some(transport.session_environment_policy()),
        },
    )
    .await
    .expect("a new chat");
    responder.set_agent_session_id(Some(opened.session_id.clone()));
    let mut app = App::new_with_project_root(root);
    app.session_id = Some(opened.session_id);
    app.host_session_controls = responder.session_controls();
    app.set_approval_rung(app.approval_rung);

    let (keys, mut input) = unbounded_channel();
    let press = |keys: &UnboundedSender<AppInput>, code, modifiers| {
        let _ = keys.send(AppInput::Key(KeyEvent::new(code, modifiers)));
    };
    for code in "Look after my issues."
        .chars()
        .map(KeyCode::Char)
        .chain([KeyCode::Enter])
    {
        press(&keys, code, KeyModifiers::NONE);
    }
    let mut keys = Some(keys);
    let mut cards = Vec::new();
    let (mut last_card, mut started) = (String::new(), false);
    let settled = tokio::time::timeout(
        Duration::from_secs(180),
        run_core_with_mode(
            &mut app,
            &transport,
            &mut input,
            &mut frames,
            &KeyMap::defaults(),
            Arc::clone(&responder),
            true,
            |app| {
                started |= app.active_prompt_id.is_some();
                if started && app.active_prompt_id.is_none() {
                    // The turn is over, and the app ends with its input.
                    keys = None;
                }
                if let (Some(card), Some(keys)) = (&app.approval, &keys) {
                    if card.request.request_id != last_card {
                        last_card.clone_from(&card.request.request_id);
                        cards.push(card.session_command.clone().unwrap_or_default());
                        let answer = if cards.len() == 1 { 'y' } else { 'n' };
                        let keys = keys.clone();
                        // The card ignores keys for its first half second.
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_millis(700)).await;
                            press(&keys, KeyCode::Char(answer), KeyModifiers::CONTROL);
                        });
                    }
                }
                Ok(())
            },
        ),
    )
    .await;
    let messages: Vec<String> = app
        .timeline
        .items()
        .iter()
        .filter_map(|item| match &item.kind {
            TimelineKind::Message(message) => Some(message.text.to_string()),
            TimelineKind::Notice(notice) => Some(notice.text.to_string()),
            _ => None,
        })
        .collect();
    assert!(
        matches!(settled, Ok(Ok(()))),
        "the turn never ended: {settled:?} {cards:?} {messages:#?} {:#?}",
        app.approval.map(|card| card.request)
    );
    transport.shutdown().unwrap();
    let requests = provider.requests();
    let results = requests
        .iter()
        .map(|request| {
            let sent = request["messages"].as_array().into_iter().flatten();
            sent.filter(|message| message["role"] == "tool")
                .map(|message| message["content"].to_string())
                .collect::<Vec<_>>()
        })
        .max_by_key(Vec::len)
        .unwrap_or_default();
    assert!(!Value::from(requests)
        .to_string()
        .contains(stand_in_gh::TOKEN));
    Turn {
        cards,
        results,
        messages,
    }
}

#[test]
fn a_read_uses_the_login_and_the_person_decides_about_refused_writes() {
    let _process_lane = common::acquire_headless_process_lane();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let Turn {
        cards,
        results,
        messages,
    } = runtime.block_on(turn());
    let seen = format!("{results:#?} {messages:#?}");
    assert_eq!(cards, [ALLOWED_WRITE, DENIED_WRITE], "{seen}");
    // The made-up `gh` prints whether it was given the login.
    let login = |index: usize| {
        let result = results.get(index).map(String::as_str).unwrap_or_default();
        ["gh-grant=match", "gh-grant=absent"]
            .into_iter()
            .find(|line| result.contains(line))
    };
    assert_eq!(login(0), Some("gh-grant=match"), "{seen}");
    assert_eq!(login(1), Some("gh-grant=absent"), "{seen}");
    assert_eq!(results.len(), 3, "{seen}");
    assert_eq!(login(2), None, "the denied write ran: {seen}");
    let said = messages
        .iter()
        .filter(|text| text.as_str() == "GitHub access used your gh login");
    assert_eq!(said.count(), 1, "{seen}");
    assert!(!messages.concat().contains(stand_in_gh::TOKEN));
}
