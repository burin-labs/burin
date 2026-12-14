mod common;

burin_tui_engine::process_guardian_test_fixture!();
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use burin_tui_app::core::{run_core_with_mode, App, AppInput};
use burin_tui_engine::{
    bring_up, AcpClientTransport, BringUpConfig, ChannelTransport, EngineConfig,
    StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use burin_tui_input::KeyMap;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

#[test]
fn default_tui_records_consecutive_and_resumed_prompts_without_previous_call_leakage() {
    let _process_lane = common::acquire_headless_process_lane();
    let ambient = EnvGuard::new(&reasoning_provider::RESOURCE_SELECTORS);
    let unrelated_resources = tempfile::tempdir().unwrap();
    for selector in reasoning_provider::RESOURCE_SELECTORS {
        ambient.set(selector, unrelated_resources.path().join("absent-resource"));
    }
    let _provider_environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let env = EnvGuard::new(&[
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_HOME",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_FLAGS_FILE",
        "BURIN_FLAGS_LOCAL_FILE",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_CACHE_DISABLE",
        "BURIN_PIPELINE_DIR",
        "GROQ_API_KEY",
        "GROQ_BASE_URL",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "HARN_HARNESS",
    ]);
    let provider = reasoning_provider::Provider::start(false);
    let project = tempfile::tempdir().unwrap();
    let host_config = provider.host_config(project.path());
    _provider_environment.set("HARN_HOST_PROVIDERS_CONFIG", &host_config);
    _provider_environment.set("HARN_PROVIDERS_CONFIG", &host_config);
    let home = common::provision_hermetic_burin_home(project.path());
    env.set("HARN_PROJECT_ROOT", project.path());
    env.set("HARN_STATE_DIR", project.path().join(".harn"));
    env.set("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir());
    env.set("BURIN_HOME", &home);
    env.set("BURIN_TUI_CONFIG_DIR", &home);
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("BURIN_CACHE_DISABLE", "1");
    env.set("GROQ_API_KEY", "synthetic-loopback-fixture");
    env.set("GROQ_BASE_URL", format!("{}/groq/v1", provider.root()));
    env.set("HARN_LLM_PROVIDER", "groq");
    env.set("HARN_LLM_MODEL", "groq/openai/gpt-oss-120b");
    env.set("HARN_HARNESS", "burin-tui");
    let flags = home.join("empty-flags.json");
    std::fs::write(&flags, "{}").unwrap();
    env.set("BURIN_FLAGS_FILE", &flags);
    env.set("BURIN_FLAGS_LOCAL_FILE", &flags);
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let root = project.path().to_str().unwrap();
        let responder = BurinHostResponder::with_config(
            project.path(),
            HostConfig {
                permission_policy: PermissionPolicy::AutoApprove,
                interactive_user_present: true,
                hermetic_context: true,
                pipeline_input_overlay: serde_json::from_value(json!({
                    "web": false, "needs_link": false
                }))
                .unwrap(),
                ..HostConfig::default()
            },
        );
        responder.set_model("groq", "groq/openai/gpt-oss-120b", None, None);
        let mut transport = ChannelTransport::spawn_with_config(
            Some(burin_tui_util::paths::resolve_pipeline(root)),
            EngineConfig::default().with_project_root(project.path()),
        )
        .expect("default product pipeline");
        let mut frames = transport.take_frames().unwrap();
        let opened = bring_up(
            &transport,
            &mut frames,
            &responder,
            root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: Some("code".into()),
                environment_policy: Some(burin_tui_engine::inherited_session_environment()),
            },
        )
        .await
        .expect("open interactive session");
        let responder = Arc::new(responder);
        responder.set_agent_session_id(Some(opened.session_id.clone()));
        let mut app = App::new_with_project_root(root);
        app.session_id = Some(opened.session_id.clone());
        app.host_session_controls = responder.session_controls();
        app.initialize_session_persistence();
        let mut previous_calls = HashSet::new();
        let mut previous_start = None;
        for turn in 1..=3 {
            provider.set_invalid_classifier(turn == 2);
            if turn == 3 {
                transport.shutdown().unwrap();
                transport = ChannelTransport::spawn_with_config(
                    Some(burin_tui_util::paths::resolve_pipeline(root)),
                    EngineConfig::default().with_project_root(project.path()),
                )
                .expect("fresh product runtime");
                frames = transport.take_frames().unwrap();
                let restored = bring_up(
                    &transport,
                    &mut frames,
                    responder.as_ref(),
                    root,
                    BringUpConfig {
                        workspace_checkpoint: false,
                        request: StartupSessionRequest::Load {
                            session_id: opened.session_id.clone(),
                        },
                        new_session_model: None,
                        set_mode: Some("code".into()),
                        environment_policy: Some(burin_tui_engine::inherited_session_environment()),
                    },
                )
                .await
                .expect("restore the recorded session before its third prompt");
                assert_eq!(restored.session_id, opened.session_id);
                assert!(format!("{:?}", restored.replay_events).contains("ready"));
            }
            let before = provider.requests().len();
            let (keys, mut input) = mpsc::unbounded_channel();
            let prompt = format!(
                "Reply with the single word ready. Do not use tools. This is prompt {turn}."
            );
            for character in prompt.chars() {
                keys.send(AppInput::Key(KeyEvent::new(
                    KeyCode::Char(character),
                    KeyModifiers::NONE,
                )))
                .unwrap();
            }
            keys.send(AppInput::Key(KeyEvent::new(
                KeyCode::Enter,
                KeyModifiers::NONE,
            )))
            .unwrap();
            drop(keys);
            tokio::time::timeout(
                Duration::from_secs(180),
                run_core_with_mode(
                    &mut app,
                    &transport,
                    &mut input,
                    &mut frames,
                    &KeyMap::defaults(),
                    Arc::clone(&responder),
                    true,
                    |_| Ok(()),
                ),
            )
            .await
            .expect("interactive turn deadline")
            .expect("interactive turn");
            assert!(!app.timeline.is_streaming());
            assert!(app.active_prompt_id.is_none());
            let replies = app
                .timeline
                .messages()
                .filter(|message| {
                    matches!(message.role, burin_tui_state::MessageRole::Assistant)
                        && message.text.contains("ready")
                })
                .count();
            assert_eq!(
                replies,
                turn,
                "each prompt reaches the actor and its reply; requests={} messages={:?}",
                provider.requests().len(),
                app.timeline
                    .messages()
                    .map(|message| &message.text)
                    .collect::<Vec<_>>()
            );
            let completion = responder
                .session_controls()
                .completion_receipt()
                .expect("product completion receipt");
            assert_eq!(completion["gate_passed"], true, "{completion}");
            assert_eq!(
                completion["stop_decision"]["accepted"], true,
                "{completion}"
            );
            let projection = transport
                .session_run_record_projection()
                .expect("captured session scope");
            let session = opened.session_id.clone();
            let path = tokio::task::spawn_blocking(move || projection.project(&session))
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let record: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
            assert_eq!(record["status"], "completed", "{record}");
            let calls = record["evidence"]["reasoning_receipts"]
                .as_array()
                .expect("recorded calls");
            let requests = provider.requests();
            assert_eq!(
                requests.len() - before,
                if turn == 2 { 4 } else { 2 },
                "classifier, its failure retries and actor actually dispatch"
            );
            reasoning_provider::assert_receipts(calls, &requests[before..]);
            reasoning_provider::assert_usage(&record, requests.len() - before);
            assert_eq!(
                record["metadata"]["run_clock"]["started_at_source"],
                "agent_run_started"
            );
            let started_at = record["started_at"].as_str().expect("canonical run start");
            assert!(!started_at.is_empty());
            assert_ne!(Some(started_at), previous_start.as_deref());
            previous_start = Some(started_at.to_string());
            for role in ["burin.classify.task_intent", "agent.main"] {
                assert!(
                    calls.iter().any(|call| call["call_role"] == role),
                    "missing {role}: {record}"
                );
            }
            assert!(calls
                .iter()
                .all(|call| call["call_role"] != "completion.judge"));
            for call in calls {
                assert!(
                    previous_calls.insert(call["call_id"].as_str().unwrap().to_string()),
                    "old calls leaked into the next run"
                );
            }
        }
        transport.shutdown().unwrap();
    });
}
