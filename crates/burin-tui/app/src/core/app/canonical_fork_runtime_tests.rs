//! The production fork owner against the linked, published Harn runtime, without a model.

use super::*;
use burin_tui_engine::{
    await_response, decode_frame, initialize_params, ChannelTransport, EngineConfig,
    LocalHostResponder, RenderEvent, Transport,
};
use harn_session_store::{
    AppendEvent, CreateSession, SessionEventKind, SessionStore, SqliteSessionStore,
};
use std::time::Duration;

fn goal_command(project: &str, session: &str, args: &[&str]) -> Value {
    let args: Vec<String> = args.iter().map(|arg| arg.to_string()).collect();
    let mut input = serde_json::Map::new();
    input.insert("session_goal_id".to_string(), json!(session));
    // The CLI's JSON flag selects transport output, not an objective token.
    input.insert("args".to_string(), json!(args));
    let result =
        burin_tui_util::harn_driver::run_pipeline(project, "session-goal", &args, true, &input)
            .unwrap();
    assert_eq!(
        result["ok"], true,
        "the canonical goal owner must actually execute: {result}"
    );
    result
}

#[tokio::test(flavor = "current_thread")]
async fn canonical_fork_linked_runtime_preserves_tip_and_acknowledges_beginning() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HARN_BINARY",
        "HARN_BINARY",
        "HARN_STATE_DIR",
        "HARN_SESSION_STORE_ROOT",
    ]);
    let binary = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/bin")
        .join(if cfg!(windows) { "harn.exe" } else { "harn" });
    assert!(
        binary.is_file(),
        "owning setup must supply the pinned runtime"
    );
    guard.set("BURIN_HARN_BINARY", binary);
    let root = tempfile::tempdir().unwrap();
    let project_root = root
        .path()
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(&project_root),
    )
    .unwrap();
    let parent = "canonical-fork-runtime-parent";
    let seeded = goal_command(
        &project_root,
        parent,
        &["set", "Preserve the parent objective"],
    );
    assert_eq!(seeded["goal"]["objective"], "Preserve the parent objective");
    // Setting the goal opens the parent's session, so only a missing one is created.
    match store
        .create(CreateSession {
            id: Some(parent.to_string()),
            cwd: Some(project_root.clone()),
            project_scope: Some(project_root.clone()),
            ..CreateSession::default()
        })
        .await
    {
        Ok(_) | Err(harn_session_store::StoreError::AlreadyExists(_)) => {}
        Err(error) => panic!("create the parent session: {error:?}"),
    }
    let messages = [
        json!({"role":"user","content":"question"}),
        json!({"role":"assistant","content":"","tool_calls":[{"id":"call-1","type":"function","function":{"name":"read_file","arguments":"{}"}}]}),
        json!({"role":"tool","content":"contents","tool_call_id":"call-1"}),
        json!({"role":"assistant","content":"answer"}),
    ];
    store
        .append(
            parent,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: "metadata".to_string(),
                },
                json!({"note":"metadata before the first source message"}),
            ),
        )
        .await
        .unwrap();
    for (index, message) in messages.iter().enumerate() {
        let kind = match index {
            1 => SessionEventKind::ToolCall,
            2 => SessionEventKind::ToolResult,
            _ => SessionEventKind::Message,
        };
        let mut event = AppendEvent::new(kind, json!({"raw_message":message}));
        event.headers.insert(
            "source_event_id".to_string(),
            format!("opaque-source-{index}"),
        );
        store.append(parent, event).await.unwrap();
        if index == 1 {
            store
                .append(
                    parent,
                    AppendEvent::new(
                        SessionEventKind::Custom {
                            custom_type: "metadata".to_string(),
                        },
                        json!({"note":"not a visible message"}),
                    ),
                )
                .await
                .unwrap();
        }
    }
    let mut transport = ChannelTransport::spawn_with_config(
        None,
        EngineConfig::default()
            .without_provider_credentials()
            .with_project_root(&project_root),
    )
    .unwrap();
    let mut frames = transport.take_frames().unwrap();
    let responder = LocalHostResponder::new();
    let timeout = Duration::from_secs(30);
    let initialize = transport
        .request("initialize", initialize_params())
        .unwrap();
    await_response(&mut frames, &transport, &responder, initialize, timeout)
        .await
        .unwrap();
    let mut app = App::new_with_project_root(project_root.clone());
    app.session_id = Some(parent.to_string());
    // A durable parent is not yet admitted to this live server. Its real
    // refusal must not erase the independently stored parent goal.
    crate::core::tests::run_command(&mut app, &transport, "/fork refused branch").unwrap();
    let refused_id = *app.pending_command_responses.keys().next().unwrap();
    let refusal = await_response(&mut frames, &transport, &responder, refused_id, timeout)
        .await
        .unwrap_err();
    assert!(
        refusal.to_string().contains("Unknown session"),
        "actual acknowledgement refusal: {refusal}"
    );
    assert!(app.handle_command_error(&json!(refused_id), &refusal.to_string(), None));
    assert_eq!(
        goal_command(&project_root, parent, &["show"])["goal"],
        seeded["goal"]
    );
    let load = transport
        .request(
            "session/load",
            json!({"sessionId":parent,"cwd":project_root,
        "environmentPolicy":{"kind":"isolated","grants":[]}}),
        )
        .unwrap();
    await_response(&mut frames, &transport, &responder, load, timeout)
        .await
        .unwrap();
    for beginning in [false, true] {
        let title = if beginning {
            "Beginning branch"
        } else {
            "Current branch"
        };
        let command = if beginning {
            format!("/side 0 {title}")
        } else {
            format!("/fork {title}")
        };
        crate::core::tests::run_command(&mut app, &transport, &command).unwrap();
        let query_id = *app.pending_command_responses.keys().next().unwrap();
        let history = await_response(&mut frames, &transport, &responder, query_id, timeout)
            .await
            .unwrap();
        // Goal commands journal their own events into the session, so the four seeded
        // messages are counted by the opaque source ids this test gave them.
        assert_eq!(
            history["positions"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|position| position["source_event_id"]
                    .as_str()
                    .is_some_and(|id| id.starts_with("opaque-source-")))
                .count(),
            4,
            "actual source-linked history reached"
        );
        assert!(
            history["tip"]["event_id"].as_u64().unwrap() > 4,
            "metadata is durable but not a display position"
        );
        let first_seeded = history["positions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|position| position["source_event_id"] == "opaque-source-0")
            .expect("the first seeded message is a source-linked position");
        assert!(first_seeded["before_boundary"]["event_id"].is_number());
        assert!(app.handle_command_response(&json!(query_id), &history));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork_id = *app.pending_command_responses.keys().next().unwrap();
        let deadline = tokio::time::Instant::now() + timeout;
        let mut title_updates = Vec::new();
        let fork = loop {
            let raw = tokio::time::timeout_at(deadline, frames.recv())
                .await
                .unwrap()
                .unwrap();
            let frame: Value = serde_json::from_str(&raw).unwrap();
            if frame["params"]["update"]["sessionUpdate"] == "session_info_update" {
                title_updates.push(frame["params"].clone());
            }
            match decode_frame(&raw) {
                RenderEvent::Response { id, result } if id.as_u64() == Some(fork_id) => {
                    break result
                }
                RenderEvent::Error { id, message, .. } if id.as_u64() == Some(fork_id) => {
                    panic!("fork refused: {message}")
                }
                RenderEvent::HostRequest { id, method, params } => transport
                    .pump_host_request(&responder, id, &method, &params)
                    .unwrap(),
                _ => {}
            }
        };
        let child = fork["sessionId"]
            .as_str()
            .expect("real fork created a child");
        assert_ne!(child, parent);
        let title_update = title_updates
            .iter()
            .find(|update| update["sessionId"] == child)
            .expect("actual child session information notification");
        assert_eq!(title_update["sessionId"], child);
        assert_eq!(
            title_update["update"]["title"], title,
            "published runtime accepted the branch name"
        );
        assert_eq!(title_update["update"]["_meta"]["branch_name"], title);
        assert_eq!(
            goal_command(&project_root, parent, &["show"])["goal"],
            seeded["goal"]
        );
        // The goal lives in the session journal, so a fork carries it exactly as far as it
        // copies the parent's history: the tip fork keeps it, the beginning fork has none.
        let child_goal = goal_command(&project_root, child, &["show"])["goal"].clone();
        if beginning {
            assert!(
                child_goal.is_null(),
                "a beginning fork copies no history, so it has no goal"
            );
        } else {
            assert_eq!(
                child_goal["objective"], seeded["goal"]["objective"],
                "a tip fork carries the goal journaled in the parent's history"
            );
        }
        let child_events = store.read_all(child).await.unwrap();
        let copied_messages: Vec<_> = child_events
            .iter()
            .filter_map(|event| event.payload.get("raw_message"))
            .collect();
        if beginning {
            assert!(
                copied_messages.is_empty(),
                "beginning fork contains no later messages"
            );
            assert!(
                child_events
                    .iter()
                    .all(|event| event.payload.get("note").is_none()),
                "beginning fork excludes metadata before the first source message"
            );
        } else {
            assert_eq!(
                copied_messages,
                messages.iter().collect::<Vec<_>>(),
                "tip fork preserves the actual tool exchange"
            );
        }
        assert!(app.handle_command_response(&json!(fork_id), &fork));
    }
    transport.shutdown().unwrap();
}
