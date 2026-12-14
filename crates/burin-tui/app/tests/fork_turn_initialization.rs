//! Exercise the product pipeline after repeated session forks, rather than an echo pipeline.
use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use burin_tui_engine::{
    await_response, bring_up, decode_frame, inherited_session_environment, session_prompt_params,
    AcpClientTransport, BringUpConfig, ChannelTransport, EngineConfig, RenderEvent,
    StartupSessionRequest, Transport,
};
use burin_tui_host::BurinHostResponder;
use burin_tui_util::test_env::EnvGuard;
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

mod common;

burin_tui_engine::process_guardian_test_fixture!();

async fn prompt(
    transport: &ChannelTransport,
    frames: &mut UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    session: &str,
) {
    let id = transport
        .request(
            "session/prompt",
            session_prompt_params(session, "Reply exactly FORK_OK. Do not use tools."),
        )
        .expect("prompt request");
    let mut visible = String::new();
    let result = tokio::time::timeout(Duration::from_secs(120), async {
        loop {
            let raw = frames.recv().await.expect("engine stays connected");
            match decode_frame(&raw) {
                RenderEvent::HostRequest { id, method, params } => {
                    transport
                        .pump_host_request(responder, id, &method, &params)
                        .expect("host reply");
                }
                RenderEvent::AgentMessageChunk { text, .. } => visible.push_str(&text),
                RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                    if let Some(delta) = update
                        .pointer("/content/visible_delta")
                        .and_then(Value::as_str)
                    {
                        visible.push_str(delta);
                    }
                }
                RenderEvent::Response {
                    id: response,
                    result,
                } if response.as_u64() == Some(id) => break result,
                RenderEvent::Error {
                    id: response,
                    message,
                    ..
                } if response.as_u64() == Some(id) => panic!("prompt failed: {message}"),
                RenderEvent::EngineExited { reason } => panic!("engine exited: {reason:?}"),
                _ => {}
            }
        }
    })
    .await
    .expect("prompt settles");
    assert!(
        visible.contains("FORK_OK"),
        "the real pipeline must reach the model and deliver its answer: {visible:?}; {result}"
    );
    assert_eq!(result["stopReason"], "end_turn", "{result}");
}

#[tokio::test(flavor = "multi_thread")]
async fn product_turns_initialize_after_forks_and_followups() {
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_CACHE_DIR",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let project = tempfile::tempdir().expect("private project");
    let home = tempfile::tempdir().expect("private home");
    env.set("BURIN_HOME", home.path());
    env.set("HARN_STATE_DIR", project.path().join(".harn"));
    env.set("HARN_PROJECT_ROOT", project.path());
    let cache = project.path().join("harn-cache");
    env.set("HARN_CACHE_DIR", &cache);
    env.set("HARN_LLM_PROVIDER", "anthropic");
    env.set("HARN_LLM_MODEL", "claude-haiku-5-5");
    std::fs::write(
        home.path().join("config.json"),
        json!({
            "privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": false}
        })
        .to_string(),
    )
    .expect("private consent fixture");
    let mock = project.path().join("reply.jsonl");
    let rows = common::with_completion_judge(
        [
            common::mock_header(),
            json!({"id": "aux", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
            json!({"id": "reply", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "FORK_OK\n\n<done>##DONE##</done>"}),
        ],
        "The requested answer was delivered.",
    );
    let fixture = rows
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&mock, fixture).expect("deterministic provider replies");
    let root = project.path().to_string_lossy().into_owned();
    let pipeline = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/pipelines/mode/auto.harn");
    let config = EngineConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock.clone()),
        ..EngineConfig::default()
    }
    .with_project_root(&root)
    .without_provider_credentials();
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline.to_string_lossy().into_owned()), config)
            .expect("real engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = BurinHostResponder::new(&root);
    let started = bring_up(
        &transport,
        &mut frames,
        &responder,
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
    .expect("initial session");
    let mut current = started.session_id;
    let mut seen = HashSet::from([current.clone()]);
    prompt(&transport, &mut frames, &responder, &current).await;
    for _ in 0..2 {
        let id = transport
            .request(
                burin_tui_protocol::method::SESSION_HISTORY_BOUNDARIES,
                json!({"sessionId": current}),
            )
            .expect("acknowledged history");
        let history = await_response(
            &mut frames,
            &transport,
            &responder,
            id,
            Duration::from_secs(30),
        )
        .await
        .expect("history response");
        assert!(
            history["tip"]["event_id"].is_number(),
            "a real prompt must have a durable boundary: {history}"
        );
        let id = transport.request(burin_tui_protocol::method::SESSION_FORK, json!({"sessionId": current, "canonicalBoundary": history["tip"], "inheritWorkspaceCheckpoint": true})).expect("fork request");
        let fork = await_response(
            &mut frames,
            &transport,
            &responder,
            id,
            Duration::from_secs(30),
        )
        .await
        .expect("fork response");
        let child = fork["sessionId"].as_str().expect("child id").to_owned();
        assert!(
            seen.insert(child.clone()),
            "fork must create a distinct child: {fork}"
        );
        let loaded = bring_up(
            &transport,
            &mut frames,
            &responder,
            &root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::Load {
                    session_id: child.clone(),
                },
                new_session_model: None,
                set_mode: Some("code".into()),
                environment_policy: Some(inherited_session_environment()),
            },
        )
        .await
        .expect("load fork");
        assert_eq!(loaded.session_id, child);
        current = child;
        prompt(&transport, &mut frames, &responder, &current).await;
        prompt(&transport, &mut frames, &responder, &current).await;
    }
    assert_eq!(seen.len(), 3);
    transport.shutdown().expect("engine shutdown");
    drop(env);

    let controls = json!([
        {"afterToolCalls": 0, "kind": "queue", "text": "Reply exactly FORK_OK. Do not use tools."},
        {"afterToolCalls": 0, "kind": "queue", "text": "Reply exactly FORK_OK. Do not use tools."}
    ])
    .to_string();
    for trial in 0..2 {
        let queued_project = tempfile::tempdir().expect("independent queued project");
        let (stdout, code) = common::run_headless_with_env(
            queued_project.path(),
            &[
                "agent",
                "--trust-workspace",
                "--ignore-workspace-config",
                "--print-json",
                "--model",
                "anthropic:claude-haiku-5-5",
                "--no-web",
                "--timeout",
                "180",
                "--inactivity-timeout",
                "60",
                "--llm-mock",
                mock.to_str().expect("mock path"),
                "--task",
                "Reply exactly FORK_OK. Do not use tools.",
                "--control-events",
                &controls,
            ],
            None,
            &[("HARN_CACHE_DIR", cache.to_string_lossy().into_owned())],
        );
        assert_eq!(code, 0, "queued trial {trial}: {stdout}");
        let result: Value = serde_json::from_str(&stdout).expect("actual CLI envelope");
        assert_eq!(result["completed"], true, "{result}");
        let fired = result["control_events"]["fired"]
            .as_array()
            .expect("measured controls");
        assert_eq!(
            fired.len(),
            2,
            "both queued turns must reach the runtime: {result}"
        );
        let store = result["conversation_artifacts"]["session_store"]
            .as_str()
            .expect("canonical store path");
        let session = result["session_id"]
            .as_str()
            .filter(|id| !id.is_empty())
            .expect("actual session");
        let database = rusqlite::Connection::open_with_flags(
            store,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .expect("read canonical store");
        let mut query = database.prepare("SELECT payload_json FROM session_events WHERE session_id = ?1 AND custom_kind = 'agent_run_terminal' ORDER BY event_id").expect("terminal query");
        let terminals: Vec<Value> = query
            .query_map([session], |row| row.get::<_, String>(0))
            .expect("terminal rows")
            .map(|row| {
                serde_json::from_str(&row.expect("terminal payload")).expect("typed terminal JSON")
            })
            .collect();
        assert_eq!(
            terminals.len(),
            3,
            "all three prompt turns must settle: {terminals:?}"
        );
        for terminal in terminals {
            let metadata = &terminal["transcript_event"]["metadata"];
            assert_eq!(metadata["terminal"]["kind"], "natural", "{terminal}");
            assert!(
                metadata["visible_reply"]
                    .as_str()
                    .is_some_and(|reply| reply.contains("FORK_OK")),
                "every queued turn must deliver its own reply: {terminal}"
            );
        }
    }
}
