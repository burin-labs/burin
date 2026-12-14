use super::*;

fn available_recap(session_id: &str, assistant_text: &str) -> serde_json::Value {
    json!({
        "state": "available",
        "snapshot": {
            "schemaVersion": 1,
            "sessionId": session_id,
            "query": {
                "sessionId": session_id,
                "runId": null,
                "turnId": null,
                "fromEventId": null,
                "limit": null
            },
            "cursor": { "lastEventId": 3, "nextEventId": null },
            "coverage": {
                "scanned": 3,
                "matched": 3,
                "pending": 0,
                "unassigned": 0,
                "truncated": false
            },
            "source": { "firstEventId": 1, "lastEventId": 3, "events": [] },
            "contentHash": "sha256:content",
            "projectionHash": "sha256:projection",
            "turns": [{
                "turnId": "turn-1",
                "runId": "run-1",
                "state": "complete",
                "prompts": [{ "text": "restored prompt", "sourceEventId": 1 }],
                "iterations": [{
                    "iteration": 1,
                    "state": "complete",
                    "assistantText": [{ "text": assistant_text, "sourceEventId": 2 }],
                    "tools": [],
                    "plans": [],
                    "progress": [],
                    "sourceEventIds": [2]
                }],
                "terminal": {
                    "state": "complete",
                    "finalStatus": "completed",
                    "stopReason": null,
                    "kind": null,
                    "owner": null,
                    "reason": null,
                    "sourceEventId": 3
                },
                "sourceEventIds": [1, 2, 3]
            }],
            "extensions": {}
        }
    })
}

fn request_pending_recap(
    app: &mut App,
    transport: &ChannelTransport,
    req_rx: &mut tokio::sync::mpsc::UnboundedReceiver<serde_json::Value>,
) -> u64 {
    assert!(app
        .request_queued_session_recap_query(transport)
        .expect("request recap")
        .is_none());
    let frame = req_rx.try_recv().expect("session recap request");
    assert_eq!(frame["method"], json!("harn.session_recap.query"));
    assert_eq!(frame["params"]["sessionId"], json!("saved-session"));
    frame["id"].as_u64().expect("recap request id")
}

#[test]
fn sessions_picker_selection_sends_session_load_and_commits_on_response() {
    // Resuming a saved session routes to the model that session ran on, and
    // routing pins that model, which writes the ambient provider and model
    // pair into the process environment. These cases are about the picker, not
    // the pin, but the write is process-wide either way: unguarded it lands in
    // whatever else is running and breaks a sibling that asserts the pair is
    // still unset. The guard holds the shared environment lock across the
    // resume and puts the pair back afterwards.
    let _guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    app.timeline
        .append_message(MessageRole::User, "current transcript");
    app.runtime.record_llm_call(10, 5, 0.25);
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(3.0),
        max_tokens: Some(1000),
    });
    run_command(&mut app, &transport, "/sessions").expect("ok");
    app.picker.as_mut().unwrap().move_down();

    confirm_modal(&mut app, &transport).expect("confirm");

    let frame = req_rx.try_recv().expect("session/load request");
    assert_eq!(frame["method"], json!("session/load"));
    assert_eq!(frame["params"]["sessionId"], json!("saved-session"));
    assert!(
        req_rx.try_recv().is_err(),
        "selection should send exactly one load request"
    );
    let request_id = frame["id"].as_u64().expect("request id");
    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app
        .timeline
        .messages()
        .any(|message| message.text == "current transcript"));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(request_id),
            result: json!({
                "session": {
                    "sessionId": "saved-session",
                    "_meta": { "harn": { "currentModeId": "architect" } }
                },
                "modes": { "currentModeId": "architect" }
            }),
        },
    );

    let recap_request_id = request_pending_recap(&mut app, &transport, &mut req_rx);
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(recap_request_id),
            result: available_recap("saved-session", "restored answer"),
        },
    );

    assert_eq!(app.session_id.as_deref(), Some("saved-session"));
    assert!(app.pending_session_load.is_none());
    assert_eq!(app.runtime.mode(), AgentMode::Architect);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.runtime.usage().input_tokens, 0);
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(3.0));
    assert!(
        app.timeline
            .messages()
            .all(|message| message.text != "current transcript"),
        "old transcript is cleared after accepted session load"
    );
    assert_eq!(app.notice_text(), Some("Session restored."));
}

#[test]
fn sessions_picker_typed_recap_supersedes_buffered_legacy_replay() {
    // Resuming a saved session routes to the model that session ran on, and
    // routing pins that model, which writes the ambient provider and model
    // pair into the process environment. These cases are about the picker, not
    // the pin, but the write is process-wide either way: unguarded it lands in
    // whatever else is running and breaks a sibling that asserts the pair is
    // still unset. The guard holds the shared environment lock across the
    // resume and puts the pair back afterwards.
    let _guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    run_command(&mut app, &transport, "/sessions").expect("ok");
    app.picker.as_mut().unwrap().move_down();
    confirm_modal(&mut app, &transport).expect("confirm");
    let request_id = req_rx.try_recv().expect("session/load request")["id"]
        .as_u64()
        .expect("request id");
    apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "saved-session".into(),
            text: "restored answer".into(),
        },
    );

    assert_eq!(app.timeline.message_count(), 0);
    assert_eq!(app.session_id.as_deref(), Some("active-session"));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(request_id),
            result: json!({ "session": { "sessionId": "saved-session" } }),
        },
    );
    let recap_request_id = request_pending_recap(&mut app, &transport, &mut req_rx);
    app.submit_text(&transport, "must not race restore")
        .expect("submission is held while recap loads");
    assert!(
        req_rx.try_recv().is_err(),
        "no prompt may race recap restore"
    );
    assert!(app
        .notice_text()
        .is_some_and(|notice| notice.contains("Waiting for the selected conversation")));
    assert_eq!(app.queued_prompts.len(), 1);
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(recap_request_id),
            result: available_recap("saved-session", "typed restored answer"),
        },
    );

    assert_eq!(app.session_id.as_deref(), Some("saved-session"));
    assert_eq!(
        app.timeline
            .messages()
            .next()
            .map(|message| message.text.as_str()),
        Some("restored prompt")
    );
    assert!(app
        .timeline
        .messages()
        .any(|message| message.text == "typed restored answer"));
    assert!(app
        .timeline
        .messages()
        .all(|message| message.text != "restored answer"));
    assert!(!app.timeline.is_streaming());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.notice_text(), Some("Session restored."));
    assert!(app
        .startup_diagnostics
        .iter()
        .any(|note| note.contains("from Harn recap")));
    assert!(app.request_queued_prompt_delivery(&transport).unwrap());
    let prompt = req_rx
        .try_recv()
        .expect("the held message reaches the restored conversation");
    assert_eq!(prompt["method"], burin_tui_protocol::method::SESSION_PROMPT);
    assert_eq!(prompt["params"]["sessionId"], "saved-session");
    assert_eq!(
        app.timeline
            .messages()
            .filter(|message| message.role == burin_tui_state::MessageRole::User
                && message.text == "must not race restore")
            .count(),
        1,
        "the submitted message must remain visible after recap replaces the timeline"
    );
}

#[test]
fn sessions_picker_replays_buffered_frames_when_recap_method_is_unavailable() {
    // Resuming a saved session routes to the model that session ran on, and
    // routing pins that model, which writes the ambient provider and model
    // pair into the process environment. These cases are about the picker, not
    // the pin, but the write is process-wide either way: unguarded it lands in
    // whatever else is running and breaks a sibling that asserts the pair is
    // still unset. The guard holds the shared environment lock across the
    // resume and puts the pair back afterwards.
    let _guard = EnvGuard::new(&["HARN_LLM_PROVIDER", "HARN_LLM_MODEL"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    run_command(&mut app, &transport, "/sessions").expect("ok");
    app.picker.as_mut().unwrap().move_down();
    confirm_modal(&mut app, &transport).expect("confirm");
    let load_request_id = req_rx.try_recv().expect("session/load request")["id"]
        .as_u64()
        .expect("request id");
    apply_render_event(
        &mut app,
        &RenderEvent::AgentMessageChunk {
            session_id: "saved-session".into(),
            text: "legacy restored answer".into(),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(load_request_id),
            result: json!({ "session": { "sessionId": "saved-session" } }),
        },
    );
    let recap_request_id = request_pending_recap(&mut app, &transport, &mut req_rx);
    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(recap_request_id),
            code: -32601,
            message: "method not found".into(),
            data: None,
        },
    );

    assert!(app
        .timeline
        .messages()
        .any(|message| message.text == "legacy restored answer"));
    assert_eq!(
        app.notice_text(),
        Some("Session restored with limited history.")
    );
    assert!(app
        .startup_diagnostics
        .iter()
        .any(|note| note.contains("compatibility replay")));
}

#[test]
fn sessions_picker_load_error_keeps_active_session_and_transcript() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    app.timeline.append_message(MessageRole::User, "keep me");
    run_command(&mut app, &transport, "/sessions").expect("ok");
    app.picker.as_mut().unwrap().move_down();
    confirm_modal(&mut app, &transport).expect("confirm");
    let request_id = req_rx.try_recv().expect("session/load request")["id"]
        .as_u64()
        .expect("request id");

    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(request_id),
            code: -32602,
            message: "unknown session: saved-session".into(),
            data: None,
        },
    );

    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app.pending_session_load.is_none());
    assert!(app
        .timeline
        .messages()
        .any(|message| message.text == "keep me"));
    let notice = app.notice_text().unwrap();
    assert_eq!(notice, "That conversation is no longer available.");
    assert!(
        !burin_tui_util::session_load_error::leaks_protocol_jargon(notice),
        "{notice}"
    );
    assert!(
        app.last_session_load_error
            .as_deref()
            .is_some_and(|error| error.contains("session/load") && error.contains("-32602")),
        "inspect keeps the protocol detail: {:?}",
        app.last_session_load_error
    );
}

#[test]
fn sessions_picker_does_not_request_load_without_runtime_capability() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    app.session_load_supported = false;
    run_command(&mut app, &transport, "/sessions").expect("ok");
    app.picker.as_mut().unwrap().move_down();
    confirm_modal(&mut app, &transport).expect("confirm");

    assert!(req_rx.try_recv().is_err());
    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app.pending_session_load.is_none());
    assert!(app.notice_text().unwrap().contains("does not advertise"));
}

#[test]
fn sessions_picker_active_selection_does_not_request_load() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "active-session",
        "Active conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    run_command(&mut app, &transport, "/sessions").expect("ok");
    confirm_modal(&mut app, &transport).expect("confirm");

    assert!(req_rx.try_recv().is_err());
    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app.pending_session_load.is_none());
    assert!(app.notice_text().unwrap().contains("already active"));
}

#[test]
fn sessions_picker_hides_empty_siblings_and_omits_token_column() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "used-session",
        "Used conversation",
        "2026-06-01T00:00:00.000Z",
    );
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &dir.path().to_string_lossy(),
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id: "empty-sibling",
            parent_session_id: None,
            title: Some("New conversation"),
            provider: "ollama",
            model: "qwen3-coder",
            source: "tui",
        },
    )
    .expect("seed unused sibling");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("empty-active".into());
    run_command(&mut app, &transport, "/sessions").expect("ok");

    let picker = app.picker.as_ref().unwrap();
    let rows = picker.filtered_items();
    assert_eq!(
        rows.iter().map(|row| row.id.as_str()).collect::<Vec<_>>(),
        vec!["empty-active", "used-session"]
    );
    assert!(
        rows.iter().all(|row| {
            row.detail
                .as_deref()
                .is_none_or(|detail| !detail.contains(" tok"))
        }),
        "picker must not show the dishonest token column: {rows:?}"
    );
}

#[test]
fn session_inspect_prints_last_protocol_load_error() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "active-session",
        "Active conversation",
        "2026-06-01T00:00:00.000Z",
    );
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());
    app.last_session_load_error = Some(
        "session/load error [-32602]: unknown session: 01a003d0-1513-7271-90aa-4542d6059498".into(),
    );

    let text = run_command(&mut app, &transport, "/session inspect")
        .expect("inspect")
        .expect("inspect text");
    assert!(text.contains("Last load error:"));
    assert!(text.contains("session/load"));
    assert!(text.contains("-32602"));
    assert!(text.contains("01a003d0-1513-7271-90aa-4542d6059498"));
}

#[test]
fn quit_closes_an_unused_launch_seed() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let project = dir.path().to_string_lossy().into_owned();
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &project,
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id: "empty-launch",
            parent_session_id: None,
            title: Some("New conversation"),
            provider: "ollama",
            model: "qwen3-coder",
            source: "tui",
        },
    )
    .expect("seed unused launch");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.clone());
    app.session_id = Some("empty-launch".into());
    app.request_quit(&transport);
    app.quit_store_cleanup
        .take()
        .expect("quit leaves the unused launch for the exit path")
        .run()
        .expect("discard unused launch");

    let leftover =
        burin_tui_util::session_catalog::describe_project_session(&project, "empty-launch")
            .expect("describe");
    assert!(
        leftover.is_none(),
        "launch-and-quit without a prompt must not leave an unused leftover: {leftover:?}"
    );
}
