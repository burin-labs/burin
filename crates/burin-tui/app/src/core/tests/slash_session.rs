mod usage;

use super::super::actions::command_to_action;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_state::{AgentStatus, MessageRole, Overlay, SpendLimits, ToolStatus};
use ratatui::crossterm::event::KeyCode;
use serde_json::{json, Value};

#[test]
fn slash_rename_and_session_delete_use_the_canonical_session_lifecycle() {
    let root = crate::core::tests::canonical_tempdir().expect("root");
    write_canonical_session(root.path(), "active-session", "Active task", "ignored");
    write_canonical_session(root.path(), "saved-session", "Saved task", "ignored");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".to_string());

    let renamed = run_command(&mut app, &transport, "/rename Fix flaky retries")
        .expect("rename")
        .expect("rename notice");
    assert!(renamed.contains("Fix flaky retries"));

    let active_error = run_command(&mut app, &transport, "/session delete active-session")
        .expect_err("active session deletion");
    assert!(active_error.contains("active session"));

    let preview = run_command(&mut app, &transport, "/session delete saved-session")
        .expect("preview")
        .expect("preview notice");
    assert!(preview.contains("Run `/session delete"));
    assert_eq!(
        burin_tui_util::session_catalog::load_project_sessions(&root.path().to_string_lossy(), 50)
            .expect("catalog")
            .entries
            .len(),
        2
    );

    run_command(
        &mut app,
        &transport,
        "/session delete saved-session confirm",
    )
    .expect("delete")
    .expect("delete notice");
    let sessions =
        burin_tui_util::session_catalog::load_project_sessions(&root.path().to_string_lossy(), 50)
            .expect("catalog")
            .entries;
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].id, "active-session");
}

#[test]
fn slash_restore_sends_harn_restore_tool_call() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.timeline.append_message(MessageRole::User, "inspect");
    app.timeline.begin_tool_call("read-1", "read");
    app.timeline
        .finish_tool_call("read-1", ToolStatus::Ok, None);
    app.timeline
        .append_message(MessageRole::Assistant, "inspected");
    app.timeline.append_message(MessageRole::User, "edit");
    app.timeline.begin_tool_call("edit-1", "edit");
    app.timeline
        .finish_tool_call("edit-1", ToolStatus::Ok, None);

    let notice = run_command(&mut app, &transport, "/restore latest")
        .expect("restore latest")
        .expect("notice");
    assert!(notice.contains("edit (edit-1)"));
    let frame = req_rx.try_recv().expect("restore request");
    assert_eq!(frame["method"], json!("session/restore_tool_call"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["toolCallId"], json!("edit-1"));
    assert_eq!(frame["params"]["paths"], json!([]));

    let notice = run_command(&mut app, &transport, "/restore 2 src/lib.rs README.md")
        .expect("restore indexed call")
        .expect("notice");
    assert!(notice.contains("2 selected path"));
    let frame = req_rx.try_recv().expect("restore request");
    assert_eq!(frame["method"], json!("session/restore_tool_call"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["toolCallId"], json!("read-1"));
    assert_eq!(frame["params"]["paths"], json!(["src/lib.rs", "README.md"]));
}

#[test]
fn slash_restore_modes_orchestrate_files_and_conversation() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.timeline.append_message(MessageRole::User, "inspect");
    app.timeline.begin_tool_call("read-1", "read");
    app.timeline
        .finish_tool_call("read-1", ToolStatus::Ok, None);
    app.timeline
        .append_message(MessageRole::Assistant, "inspected");
    app.timeline.append_message(MessageRole::User, "edit");
    app.timeline.begin_tool_call("edit-1", "edit");
    app.timeline
        .finish_tool_call("edit-1", ToolStatus::Ok, None);

    let notice = run_command(&mut app, &transport, "/restore edit-1 --mode convo")
        .expect("restore convo")
        .expect("notice");
    assert!(notice.contains("convo restore"));
    let frame = req_rx.try_recv().expect("truncate request");
    assert_eq!(frame["method"], json!("session/truncate"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["keepFirst"], json!(3));
    assert_eq!(frame["params"]["reason"], json!("restore_tool_call"));
    assert!(
        req_rx.try_recv().is_err(),
        "convo mode should not restore files"
    );

    let notice = run_command(&mut app, &transport, "/restore mode=both edit-1 src/lib.rs")
        .expect("restore both")
        .expect("notice");
    assert!(notice.contains("both restore"));
    let frame = req_rx.try_recv().expect("file restore request");
    assert_eq!(frame["method"], json!("session/restore_tool_call"));
    assert_eq!(frame["params"]["toolCallId"], json!("edit-1"));
    assert_eq!(frame["params"]["paths"], json!(["src/lib.rs"]));
    let frame = req_rx.try_recv().expect("truncate request");
    assert_eq!(frame["method"], json!("session/truncate"));
    assert_eq!(frame["params"]["keepFirst"], json!(3));
}

#[test]
fn slash_restore_queues_during_an_active_turn_and_rejects_other_unavailable_states() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline.begin_tool_call("edit-1", "edit");
    app.timeline
        .finish_tool_call("edit-1", ToolStatus::Ok, None);

    let error = run_command(&mut app, &transport, "/restore edit-1").expect_err("no session");
    assert!(error.contains("No active session"));

    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    let notice = run_command(&mut app, &transport, "/restore edit-1")
        .expect("active turn queues")
        .expect("queue notice");
    assert_eq!(notice, "Queued /restore to run after this turn.");

    app.active_prompt_id = None;
    assert_eq!(
        app.discard_deferred_conversation_command(),
        Some("/restore".to_string())
    );
    let error = run_command(&mut app, &transport, "/restore missing").expect_err("missing call");
    assert!(error.contains("No tool call found"));

    let mut empty_app = App::new();
    empty_app.session_id = Some("sess-1".into());
    let error = run_command(&mut empty_app, &transport, "/restore").expect_err("empty timeline");
    assert!(error.contains("No tool call to restore"));

    let error = run_command(
        &mut app,
        &transport,
        "/restore edit-1 --mode convo src/lib.rs",
    )
    .expect_err("convo path filters");
    assert!(error.contains("does not accept path filters"));
}

/// `/rewind` is the Esc Esc rewind, not a second rollback request.
#[test]
fn slash_rewind_opens_the_same_picker_as_esc_esc() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.session_load_supported = true;

    assert_eq!(run_command(&mut app, &transport, "/rewind"), Ok(None));
    assert_ne!(app.ui.overlay(), Overlay::RewindPicker);
    assert!(app
        .notice_text()
        .expect("nothing to rewind")
        .starts_with("Nothing to rewind yet"));

    let echo = app
        .timeline
        .append_message(MessageRole::User, "edit greet.py");
    let identity = app.prompt_identity(&echo);
    app.bind_user_message_anchor(Some(&identity), "evt-1".to_string());
    assert_eq!(run_command(&mut app, &transport, "/rewind"), Ok(None));
    assert_eq!(app.ui.overlay(), Overlay::RewindPicker);
    assert!(
        req_rx.try_recv().is_err(),
        "opening the picker sends nothing"
    );
}

#[test]
fn slash_rewind_queues_during_an_active_turn_and_rejects_arguments() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.active_prompt_id = Some(7);
    let notice = run_command(&mut app, &transport, "/rewind")
        .expect("active turn queues")
        .expect("queue notice");
    assert_eq!(notice, "Queued /rewind to run after this turn.");

    app.active_prompt_id = None;
    assert_eq!(
        app.discard_deferred_conversation_command(),
        Some("/rewind".to_string())
    );
    for args in ["/rewind redo", "/rewind sideways"] {
        assert_eq!(
            run_command(&mut app, &transport, args),
            Err("Usage: /rewind".to_string())
        );
    }
}

#[test]
fn slash_portal_open_links_active_session_when_health_is_running() {
    let _guard = EnvGuard::new(&["BURIN_HOME", "BURIN_PORTAL_URL", "BURIN_PORTAL_ROOT"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    let project_root = home.path().join("burin code");
    std::fs::create_dir_all(&project_root).expect("project root");
    std::env::set_var("BURIN_HOME", home.path());
    let (base_url, server) = spawn_portal_health_server();
    std::env::set_var("BURIN_PORTAL_URL", &base_url);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project_root.to_string_lossy().to_string());
    app.session_id = Some("abc/def".to_string());

    let notice = run_command(&mut app, &transport, "/portal open")
        .expect("portal open")
        .expect("notice");
    server.join().expect("health server");
    assert!(notice.contains(&format!("Portal already running at {base_url}.")));
    assert!(notice.contains("/sessions/burin%20code/abc%2Fdef"));
    assert!(!notice.contains("not yet wired in the Rust TUI"));
}

#[test]
fn slash_gui_open_emits_handoff_link_with_editor_location() {
    let project = crate::core::tests::canonical_tempdir().expect("project");
    let src = project.path().join("src");
    std::fs::create_dir_all(&src).expect("src dir");
    std::fs::write(src.join("main.rs"), "fn main() {}\nprintln!();\n").expect("file");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().to_string());
    app.session_id = Some("sess-1".to_string());

    let notice = run_command(
        &mut app,
        &transport,
        "/gui open --file src/main.rs --line 2 --column 5 \
         --selection-start-line 2 --selection-start-column 5 \
         --selection-end-line 2 --selection-end-column 12",
    )
    .expect("gui open")
    .expect("notice");

    assert!(notice.contains("Open in Burin Code GUI:"));
    assert!(notice.contains("burin://handoff/?envelope="));
    assert!(notice.contains("Session: sess-1"));
    assert!(notice.contains("File:    src/main.rs:2:5"));
    assert!(!notice.contains("not yet wired in the Rust TUI"));
}

#[test]
fn slash_keys_hidden_entry_can_cancel_without_storing_secret() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_CREDENTIAL_STORE_PATH", "BURIN_SKIP_KEYCHAIN"]);
    std::env::set_var(
        "BURIN_CREDENTIAL_STORE_PATH",
        temp.path().join("credentials.json"),
    );

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    run_command(&mut app, &transport, "/keys set openai")
        .expect("keys set")
        .expect("notice");
    let secret = "sk-cancelled-secret";
    app.composer.insert_str(secret);

    assert_eq!(
        command_to_action(&app, "tui.cancel", press(KeyCode::Esc)),
        Action::CancelCredentialEntry
    );
    super::actions::apply_action(&mut app, &transport, Action::CancelCredentialEntry)
        .expect("cancel hidden credential");
    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    let notice = app.notice_text().expect("cancel notice");
    assert!(notice.contains("Cancelled credential entry for openai"));
    assert!(!notice.contains(secret));

    let list = run_command(&mut app, &transport, "/keys list")
        .expect("keys list")
        .expect("notice");
    // The listing names where keys are stored before it names the keys, so a
    // user on a box with no keyring is told their secrets are in a plain file.
    assert!(list.starts_with("Storage: "), "{list}");
    assert!(list.ends_with("No credentials stored."), "{list}");
}

#[test]
fn slash_workspace_anchor_commands_send_live_acp_requests_and_render_responses() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let project_root = temp.path().join("project");
    let extra_root = project_root.join("extra");
    let next_root = project_root.join("next");
    std::fs::create_dir_all(&extra_root).unwrap();
    std::fs::create_dir_all(&next_root).unwrap();
    let expected_extra_root = extra_root
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let expected_next_root = next_root
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let cases: &[(&str, &str, Value, &[&str])] = &[
        (
            "/roots",
            "harn.session_workspace_roots",
            json!({
                "workspaceAnchor": {
                    "primary": "/repo",
                    "additional_roots": [{"path": "/docs", "mount_mode": "read_only"}],
                },
            }),
            &["Workspace roots", "primary: /repo", "- read_only: /docs"],
        ),
        (
            "/add-root extra --mode sandboxed",
            "harn.session_add_root",
            json!({
                "workspaceAnchor": {
                    "primary": "/repo",
                    "additional_roots": [{"path": "/docs", "mount_mode": "sandboxed"}],
                },
            }),
            &["Added workspace root", "- sandboxed: /docs"],
        ),
        (
            "/reanchor next",
            "harn.session_reanchor",
            json!({
                "workspaceAnchor": {
                    "primary": "/repo-next",
                    "additional_roots": [],
                },
            }),
            &["Re-anchored workspace", "primary: /repo-next"],
        ),
    ];

    for (input, method, response, expected_notice_parts) in cases {
        let (transport, mut req_rx) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(project_root.to_string_lossy().into_owned());
        app.session_id = Some("sess-anchor".into());
        let notice = run_command(&mut app, &transport, input)
            .unwrap_or_else(|error| panic!("{input} errored: {error}"))
            .expect("notice");
        assert!(notice.contains("workspace"), "{input}: {notice}");

        let frame = req_rx.try_recv().expect("ACP request");
        assert_eq!(frame["method"], json!(method), "{input}");
        assert_eq!(
            frame["params"]["sessionId"],
            json!("sess-anchor"),
            "{input}"
        );
        match *method {
            "harn.session_add_root" => {
                assert_eq!(frame["params"]["mountMode"], json!("sandboxed"));
                assert_eq!(frame["params"]["path"], json!(expected_extra_root));
            }
            "harn.session_reanchor" => {
                assert_eq!(frame["params"]["carryTranscript"], json!(true));
                assert_eq!(frame["params"]["compact"], json!(false));
                assert_eq!(frame["params"]["path"], json!(expected_next_root));
            }
            _ => {}
        }
        let request_id = frame["id"].as_u64().expect("request id");
        assert!(app.pending_command_responses.contains_key(&request_id));

        apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: json!(request_id),
                result: response.clone(),
            },
        );
        let rendered_notice = app.notice_text().expect("rendered notice");
        for part in *expected_notice_parts {
            assert!(rendered_notice.contains(part), "{input}: {rendered_notice}");
        }
        assert!(!app.pending_command_responses.contains_key(&request_id));
    }
}

#[test]
fn slash_fork_to_new_session_loads_fork_and_reanchors_it() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let project_root = temp.path().join("project");
    let next_root = project_root.join("next");
    std::fs::create_dir_all(&next_root).unwrap();
    let expected_next_root = next_root
        .canonicalize()
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new_with_project_root(project_root.to_string_lossy().into_owned());
    app.session_id = Some("sess-parent".to_string());
    app.session_load_supported = true;

    let notice = run_command(
        &mut app,
        &transport,
        "/fork-to-new-session next --compact --no-carry",
    )
    .expect("fork-to-new-session starts")
    .expect("notice");
    assert!(notice.contains("Forking active session"));
    assert!(!notice.contains("not yet wired"));
    let history_request = req_rx.try_recv().expect("acknowledged history request");
    assert_eq!(
        history_request["method"],
        json!("harn.session_history.boundaries")
    );
    handle_frame(
        &mut app, &transport, &responder, true,
        &json!({"jsonrpc":"2.0", "id":history_request["id"], "result": {
            "tip": {"schema":"harn.canonical_session_boundary.v1", "session_id":"sess-parent", "event_id":17, "record_hash":"ack-tip"},
            "positions":[]
        }}).to_string(), &mut |_| Ok(()),
    ).expect("history response");
    let fork_request = req_rx.try_recv().expect("session/fork request");
    assert_eq!(fork_request["method"], json!("session/fork"));
    assert_eq!(fork_request["params"]["sessionId"], json!("sess-parent"));
    assert_eq!(
        fork_request["params"]["canonicalBoundary"]["event_id"],
        json!(17)
    );
    assert!(fork_request["params"].get("keepFirst").is_none());
    let fork_request_id = fork_request["id"].as_u64().expect("fork request id");

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &json!({
            "jsonrpc": "2.0",
            "id": fork_request_id,
            "result": {
                "sessionId": "sess-fork",
                "modes": { "currentModeId": "agent" }
            }
        })
        .to_string(),
        &mut |_| Ok(()),
    )
    .expect("fork response");

    let load_request = req_rx.try_recv().expect("session/load request");
    assert_eq!(load_request["method"], json!("session/load"));
    assert_eq!(load_request["params"]["sessionId"], json!("sess-fork"));
    let load_request_id = load_request["id"].as_u64().expect("load request id");
    assert!(app.pending_session_load.is_some());

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &json!({
            "jsonrpc": "2.0",
            "id": load_request_id,
            "result": {
                "session": {
                    "sessionId": "sess-fork",
                    "_meta": { "harn": { "currentModeId": "agent" } }
                },
                "modes": { "currentModeId": "agent" }
            }
        })
        .to_string(),
        &mut |_| Ok(()),
    )
    .expect("load response");

    assert_eq!(app.session_id.as_deref(), Some("sess-fork"));
    let reanchor_request = req_rx.try_recv().expect("reanchor request");
    assert_eq!(reanchor_request["method"], json!("harn.session_reanchor"));
    assert_eq!(reanchor_request["params"]["sessionId"], json!("sess-fork"));
    assert_eq!(
        reanchor_request["params"]["path"],
        json!(expected_next_root.clone())
    );
    assert_eq!(reanchor_request["params"]["carryTranscript"], json!(false));
    assert_eq!(reanchor_request["params"]["compact"], json!(true));
    let reanchor_request_id = reanchor_request["id"].as_u64().expect("reanchor id");

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &json!({
            "jsonrpc": "2.0",
            "id": reanchor_request_id,
            "result": {
                "workspaceAnchor": {
                    "primary": expected_next_root.clone(),
                    "additional_roots": []
                }
            }
        })
        .to_string(),
        &mut |_| Ok(()),
    )
    .expect("reanchor response");

    let rendered_notice = app.notice_text().expect("rendered notice");
    assert!(rendered_notice.contains("Re-anchored workspace"));
    assert!(rendered_notice.contains("additional roots: none"));
}

#[test]
fn slash_analyze_feedback_surfaces_session_artifacts_and_skill() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let root = dir.path();
    let conversations = root.join(".burin").join("conversations");
    std::fs::create_dir_all(&conversations).expect("conversations dir");
    std::fs::write(conversations.join("sess-1.feedback.jsonl"), "{}\n").expect("feedback");
    let events = root.join(".harn").join("events.sqlite");
    std::fs::create_dir_all(events.parent().unwrap()).expect("harn dir");
    std::fs::write(&events, "").expect("events");
    let skill = root
        .join(".claude")
        .join("skills")
        .join("analyze-burin-feedback")
        .join("SKILL.md");
    std::fs::create_dir_all(skill.parent().unwrap()).expect("skill dir");
    std::fs::write(&skill, "# analyze\n").expect("skill");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    let notice = run_command(&mut app, &transport, "/analyze-feedback")
        .expect("analyze-feedback")
        .expect("notice");
    assert!(notice.contains("Feedback analysis target: sess-1"));
    assert!(notice.contains("sess-1.feedback.jsonl"));
    assert!(notice.contains("session-store.sqlite"));
    assert!(notice.contains("events.sqlite"));
    assert!(notice.contains("analyze-burin-feedback"));
    assert!(!notice.contains("not yet wired in the Rust TUI"));
}

#[test]
fn slash_session_lists_saved_conversations_through_shared_catalog() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    write_canonical_session(
        dir.path(),
        "sess-1",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/session list")
        .expect("session list")
        .expect("notice");

    let short = burin_tui_util::session_identity::short_id("sess-1");
    assert!(notice.contains("Saved sessions: 1"));
    assert!(notice.contains(&format!("{short} (sess-1): Saved conversation")));
    assert!(!notice.contains("not yet wired in the Rust TUI"));
}

#[test]
fn slash_session_resume_sends_session_load_request() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    write_canonical_session(
        dir.path(),
        "saved-session",
        "Saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("active-session".into());

    let notice = run_command(&mut app, &transport, "/session resume saved")
        .expect("session resume")
        .expect("notice");

    assert!(notice.contains("Loading session Saved conversation (saved-session)."));
    assert_eq!(app.ui.overlay(), Overlay::None);
    let frame = req_rx.try_recv().expect("session/load request");
    assert_eq!(frame["method"], json!("session/load"));
    assert_eq!(frame["params"]["sessionId"], json!("saved-session"));
    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app.pending_session_load.is_some());
}

#[test]
fn slash_session_resume_uses_runtime_capability_guard() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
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

    let notice = run_command(&mut app, &transport, "/session load saved-session")
        .expect("session resume")
        .expect("notice");

    assert!(notice.contains("does not advertise loadSession"));
    assert!(req_rx.try_recv().is_err());
    assert_eq!(app.session_id.as_deref(), Some("active-session"));
    assert!(app.pending_session_load.is_none());
}

#[test]
fn slash_lsp_reports_workspace_daemon_status() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/lsp status")
        .expect("lsp status")
        .expect("notice");

    assert!(notice.contains("LSP status"));
    assert!(notice.contains("workspace service: degraded"));
    assert!(notice.contains("no daemon state file exists"));
    assert!(!notice.contains("not yet wired in the Rust TUI"));
}

#[cfg(unix)]
#[test]
fn slash_subagents_stop_records_recursive_handoff_and_parent_takeover() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let stop_result = r#"{"schemaVersion":1,"ok":true,"data":{"_type":"agent_stop_result","schema":"harn.agent_stop.result.v1","status":"stopped","worker_id":"wkr-middle","session_id":"agent-stop-middle","summary":"middle found the migration guard","handoff":{"_type":"handoff_artifact","kind":"agent_stop","reason":"middle found the migration guard","budget_remaining":{"tokens":24},"confidence":0.78,"evidence_refs":[{"kind":"worker_snapshot","path":"/tmp/wkr-middle.json"}],"metadata":{"workspace_anchor":{"primary":"/workspace/middle"},"worker_id":"wkr-middle","outcome":"middle found the migration guard"}},"children":[{"_type":"agent_stop_result","status":"stopped","worker_id":"wkr-leaf","summary":"leaf checked the nested guard","handoff":{"reason":"leaf checked the nested guard","metadata":{"worker_id":"wkr-leaf"}},"children":[]}],"handoffs":[]},"error":null,"warnings":[]}"#;
    let (fake_harn, args_path, input_path) = fake_harn_capture_script(temp.path(), stop_result);
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    std::env::set_var("BURIN_HARN_BINARY", &fake_harn);
    std::env::set_var(
        "BURIN_PIPELINE_DIR",
        repo_root.join("Sources/BurinCore/Resources/pipelines"),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo_root.to_string_lossy().into_owned());
    app.session_id = Some("sess-parent".to_string());

    let notice = run_command(
        &mut app,
        &transport,
        "/subagents stop wkr-middle --reason parent-takeover",
    )
    .expect("stop")
    .expect("notice");
    assert!(notice.contains("typed handoff"), "notice: {notice}");
    let argv = std::fs::read_to_string(&args_path).expect("captured argv");
    assert!(argv.contains("subagents/stop.harn"), "argv:\n{argv}");
    let input: Value =
        serde_json::from_str(&std::fs::read_to_string(&input_path).expect("input")).unwrap();
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["graceful"], json!(true));
    assert_eq!(input["reason"], json!("parent-takeover"));

    let handoff = app
        .overlay_data
        .subagents
        .last_handoff
        .as_ref()
        .expect("handoff");
    assert_eq!(handoff.handle, "wkr-middle");
    assert_eq!(
        handoff.workspace_anchor.as_deref(),
        Some("/workspace/middle")
    );
    assert_eq!(handoff.budget.as_deref(), Some("24 token(s)"));
    assert_eq!(handoff.confidence.as_deref(), Some("78%"));
    assert!(handoff
        .evidence_refs
        .iter()
        .any(|evidence| evidence.contains("/tmp/wkr-middle.json")));
    assert!(handoff
        .nested
        .iter()
        .any(|row| row.handle == "wkr-leaf" && row.summary.contains("nested guard")));

    let takeover = run_command(&mut app, &transport, "/subagents takeover parent")
        .expect("takeover")
        .expect("notice");
    assert!(takeover.contains("Submitted parent takeover"));
    let frame = req_rx.try_recv().expect("takeover prompt frame");
    assert_eq!(frame["method"], json!("session/prompt"));
    let frame_text = frame.to_string();
    assert!(frame_text.contains("typed Harn handoff"));
    assert!(frame_text.contains("wkr-leaf"));
    assert!(frame_text.contains("/workspace/middle"));
}

#[cfg(unix)]
#[test]
fn slash_subagents_stop_accepts_boolean_flags_before_handle() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (fake_harn, args_path, input_path) = fake_harn_capture_script(
        temp.path(),
        r#"{"schemaVersion":1,"ok":true,"data":{"ok":true},"error":null,"warnings":[]}"#,
    );
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    std::env::set_var("BURIN_HARN_BINARY", &fake_harn);
    std::env::set_var(
        "BURIN_PIPELINE_DIR",
        repo_root.join("Sources/BurinCore/Resources/pipelines"),
    );

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo_root.to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/subagents stop --hard wkr-middle")
        .expect("stop")
        .expect("notice");
    assert!(notice.contains("Stop requested"), "notice: {notice}");
    let argv = std::fs::read_to_string(&args_path).expect("captured argv");
    assert!(argv.contains("subagents/stop.harn"), "argv:\n{argv}");
    let input: Value =
        serde_json::from_str(&std::fs::read_to_string(&input_path).expect("input")).unwrap();
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["graceful"], json!(false));
    assert!(app.overlay_data.subagents.last_handoff.is_none());
}

#[test]
fn slash_cancel_surfaces_send_failure() {
    let (transport, req_rx) = ChannelTransport::for_test();
    drop(req_rx);
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);

    let message = run_command(&mut app, &transport, "/cancel")
        .expect("cancel still finalizes locally")
        .expect("notice");

    // Even when the wire send fails, the turn finalizes locally and the user is
    // told gently that the engine may still be finishing — no raw wire jargon.
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert!(
        message.contains("may still be finishing"),
        "message: {message}"
    );
}

#[test]
fn slash_cancel_surfaces_missing_session_id() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);

    let message = run_command(&mut app, &transport, "/cancel")
        .expect("cancel still finalizes locally")
        .expect("notice");

    // No session id → nothing to notify; still finalizes locally and warns the
    // engine may still be finishing rather than leaking "no active session id".
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert!(
        message.contains("may still be finishing"),
        "message: {message}"
    );
}

#[test]
fn slash_model_use_selector_pins_next_session_without_active_session() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                {
                    "id": "fixture",
                    "display_name": "Fixture Local",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-fast-2026",
                    "name": "Fixture Fast",
                    "provider": "fixture"
                }
            ],
            "aliases": [
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "fixture" }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let result = run_command(&mut app, &transport, "/model use fixture-fast").expect("ok");

    assert!(result.is_none());
    assert!(
        req_rx.try_recv().is_err(),
        "no live session pin without session"
    );
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.provider, "fixture");
    assert_eq!(selected.model, "fixture-fast-2026");
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert!(app
        .notice_text()
        .unwrap()
        .contains("Model selected for new sessions"));
}

#[test]
fn slash_sessions_opens_sessions_picker() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "sess-1",
        "Active conversation",
        "2026-05-31T00:00:00.000Z",
    );
    write_canonical_session(
        dir.path(),
        "sess-2",
        "Newer saved conversation",
        "2026-06-01T00:00:00.000Z",
    );

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    run_command(&mut app, &transport, "/sessions").expect("ok");
    assert_eq!(app.ui.overlay(), Overlay::SessionsPicker);
    let picker = app.picker.as_ref().unwrap();
    assert_eq!(picker.total_len(), 2);
    let rows = picker.filtered_items();
    assert_eq!(rows[0].id, "sess-1");
    assert!(rows[0].detail.as_deref().unwrap().contains("active"));
    assert_eq!(rows[1].id, "sess-2");
    assert!(rows[1].label.contains("Newer saved conversation"));
}

#[test]
fn slash_sessions_shows_empty_state_for_projects_without_saved_conversations() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    run_command(&mut app, &transport, "/sessions").expect("ok");

    assert_eq!(app.ui.overlay(), Overlay::SessionsPicker);
    assert_eq!(app.picker.as_ref().unwrap().total_len(), 0);
    assert!(app
        .notice_text()
        .unwrap()
        .contains("No saved conversations found"));
}

#[test]
fn slash_sessions_ignores_legacy_conversation_files() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let conversations = dir.path().join(".burin").join("conversations");
    std::fs::create_dir_all(&conversations).unwrap();
    std::fs::write(conversations.join("broken.json"), "{").unwrap();

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    run_command(&mut app, &transport, "/sessions").expect("ok");

    assert_eq!(app.picker.as_ref().unwrap().total_len(), 0);
    assert!(app
        .notice_text()
        .unwrap()
        .contains("No saved conversations found"));
}

#[test]
fn slash_restart_harn_requests_idle_supervisor_restart() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("session-restart".to_string());

    let notice = run_command(&mut app, &transport, "/restart-harn")
        .expect("ok")
        .expect("restart notice");

    assert!(app.restart_harn_requested);
    assert!(notice.contains("Restarting the Harn supervisor"));
}

#[test]
fn slash_restart_harn_queues_during_an_active_turn() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("session-active".to_string());
    app.active_prompt_id = Some(7);

    let notice = run_command(&mut app, &transport, "/restart-harn")
        .expect("active turn queues")
        .expect("queue notice");

    assert!(!app.restart_harn_requested);
    assert_eq!(notice, "Queued /restart-harn to run after this turn.");
    assert_eq!(
        app.discard_deferred_conversation_command(),
        Some("/restart-harn".to_string())
    );
}

#[test]
fn slash_restart_harn_reports_external_acp_endpoint() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("session-external".to_string());
    app.restart_harn_supported = false;

    let notice = run_command(&mut app, &transport, "/restart-harn")
        .expect("ok")
        .expect("restart notice");

    assert!(!app.restart_harn_requested);
    assert!(notice.contains("external ACP endpoint"));
}

#[test]
fn slash_staged_fs_commands_require_active_session() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let error = run_command(&mut app, &transport, "/apply-mode staged").expect_err("no session");
    assert!(error.contains("No active session"));

    let error = run_command(&mut app, &transport, "/apply").expect_err("no session");
    assert!(error.contains("No active session"));

    let error = run_command(&mut app, &transport, "/discard-staged").expect_err("no session");
    assert!(error.contains("No active session"));
}

#[cfg(unix)]
#[test]
fn slash_fork_queries_acknowledged_history_when_session_active() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    let result = run_command(&mut app, &transport, "/fork my-branch").expect("ok");
    let notice = result.expect("a confirmation notice");
    assert_eq!(
        notice,
        "Reading acknowledged conversation history before forking."
    );
    let request = requests.try_recv().expect("history query");
    assert_eq!(request["method"], "harn.session_history.boundaries");
    assert_eq!(request["params"], json!({"sessionId":"sess-1"}));
    assert!(
        requests.try_recv().is_err(),
        "fork waits for acknowledged history"
    );
}

#[test]
fn slash_side_selected_message_refuses_without_sending_or_clearing_goal() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    let error = run_command(&mut app, &transport, "/side 5 selected")
        .expect_err("display counts are not canonical identities");
    assert!(error.contains("canonical message identities"));
    assert!(requests.try_recv().is_err());
    assert!(app.pending_command_responses.is_empty());
}

#[test]
fn slash_acp_sender_errors_without_session() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let err = run_command(&mut app, &transport, "/compact be terse").expect_err("no session yet");
    assert!(err.contains("No active session"));
}

#[test]
fn slash_attach_help_uses_shared_local_agent_client() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let notice = run_command(&mut app, &transport, "/attach --help")
        .expect("attach help")
        .expect("notice");
    assert!(notice.contains("Harn Agents API"));
    assert!(!notice.contains("not yet wired"));
    assert!(app
        .background_rx
        .as_mut()
        .expect("background rx")
        .try_recv()
        .is_err());
}

#[test]
fn slash_limit_without_session_seeds_next_harn_session() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp config root");
    let config_path = temp.path().join("config.json");
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    // Set a USD cap.
    let set =
        run_command_with_agent_config_path(&mut app, &transport, "/limit $1.50", &config_path)
            .expect("ok")
            .expect("notice");
    assert!(set.contains("$1.50"), "{set}");
    assert!(set.contains("future Harn sessions"), "{set}");
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(1.5));
    assert_eq!(
        burin_tui_util::agent_config::load_from_path(&config_path)
            .spending_limits()
            .max_cost_usd,
        Some(1.5)
    );
    assert!(
        req_rx.try_recv().is_err(),
        "no active session should avoid sending a live budget frame"
    );
    // Show current (no args).
    let show = run_command_with_agent_config_path(&mut app, &transport, "/limit", &config_path)
        .expect("ok")
        .expect("notice");
    assert!(show.contains("$1.50"), "{show}");
    assert!(
        show.contains("agent.spendingLimits.maxCostUsd in"),
        "{show}"
    );
    assert!(!show.contains("product default"), "{show}");
    // Token cap.
    run_command_with_agent_config_path(&mut app, &transport, "/limit 50000tok", &config_path)
        .expect("ok");
    assert_eq!(app.runtime.spend_limits().max_tokens, Some(50_000));
    assert_eq!(app.runtime.spend_limits().max_cost_usd, None);
    assert_eq!(
        burin_tui_util::agent_config::load_from_path(&config_path).spending_limits(),
        burin_tui_util::agent_config::SpendingLimitsConfig {
            enabled: true,
            max_cost_usd: None,
            max_tokens: Some(50_000),
        }
    );
    // Clear.
    run_command_with_agent_config_path(&mut app, &transport, "/limit off", &config_path)
        .expect("ok");
    assert!(app.runtime.spend_limits().is_unset());
    assert_eq!(
        app.spend_ceiling_source,
        burin_tui_util::agent_config::SpendCeilingSource::OptedOut(
            burin_tui_util::agent_config::SpendOptOutOwner::UserConfig,
        )
    );
    // `/limit off` must persist an EXPLICIT opt-out. Clearing the fields alone
    // would now re-arm the product default ceiling on the next launch, so the
    // stored block has to say `enabled: false` and resolve to no ceiling at all.
    let persisted = burin_tui_util::agent_config::load_from_path(&config_path);
    assert!(!persisted.spending_limits().enabled);
    assert_eq!(
        persisted.resolved_spending_limits(),
        burin_tui_util::agent_config::ResolvedSpendingLimits {
            max_cost_usd: None,
            max_tokens: None,
            // Not `::default()`. The default source is the PRODUCT DEFAULT,
            // which is the uncapped-by-omission state `/limit off` exists to be
            // distinguishable from -- comparing against it would let a run that
            // simply never resolved a ceiling pass as an operator's choice.
            source: burin_tui_util::agent_config::SpendCeilingSource::OptedOut(
                burin_tui_util::agent_config::SpendOptOutOwner::UserConfig,
            ),
        }
    );
}

/// bc#8750: the HUD showed `$0.11 / $1.00` with nothing saying where the
/// denominator came from, and a ceiling a person cannot account for reads as
/// something done to them. The resolver has always known which of the three
/// layers armed the number; it was dropped on the way to the UI. The
/// falsifier is that `/limit` names the setting AND what reaching it does,
/// and that the two named layers are actually distinguished rather than one
/// constant string.
#[test]
fn slash_limit_names_the_setting_that_armed_the_ceiling() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp config root");
    let config_path = temp.path().join("config.json");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    });

    app.spend_ceiling_source = burin_tui_util::agent_config::SpendCeilingSource::ProductDefault;
    let shown = run_command_with_agent_config_path(&mut app, &transport, "/limit", &config_path)
        .expect("ok")
        .expect("notice");
    assert!(shown.contains("$1.00"), "{shown}");
    assert!(
        shown.contains("product default"),
        "the layer that armed the ceiling must be named: {shown}"
    );
    assert!(
        shown.contains("stops the run"),
        "the consequence of reaching the ceiling must be stated: {shown}"
    );

    // The negative control for a constant string: a different layer must
    // produce different words, or the message is decoration.
    app.spend_ceiling_source = burin_tui_util::agent_config::SpendCeilingSource::UserConfig(
        burin_tui_util::agent_config::SpendDimensions::Cost,
    );
    let user = run_command_with_agent_config_path(&mut app, &transport, "/limit", &config_path)
        .expect("ok")
        .expect("notice");
    assert_ne!(
        shown, user,
        "two different ceiling layers must not read identically"
    );
    assert!(
        !user.contains("product default"),
        "a user-set ceiling must not be reported as the product default: {user}"
    );
}

#[test]
fn slash_limit_rearms_active_harn_session() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp config root");
    let config_path = temp.path().join("config.json");
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());

    let set =
        run_command_with_agent_config_path(&mut app, &transport, "/limit $1.50", &config_path)
            .expect("ok")
            .expect("notice");
    assert!(set.contains("this and future Harn sessions"), "{set}");
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(1.5));
    assert_eq!(
        burin_tui_util::agent_config::load_from_path(&config_path)
            .spending_limits()
            .max_cost_usd,
        Some(1.5)
    );
    let frame = req_rx.try_recv().expect("budget re-arm frame");
    assert_eq!(frame["method"], json!("session/set_budget"));
    assert!(frame.get("id").is_none(), "set_budget is a notification");
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["llm_cost_usd"], json!(1.5));
    assert!(frame["params"]["llm_tokens"].is_null());

    run_command_with_agent_config_path(&mut app, &transport, "/limit 50000tok", &config_path)
        .expect("ok");
    assert_eq!(app.runtime.spend_limits().max_tokens, Some(50_000));
    assert_eq!(app.runtime.spend_limits().max_cost_usd, None);
    let frame = req_rx.try_recv().expect("token budget re-arm frame");
    assert_eq!(frame["method"], json!("session/set_budget"));
    assert!(frame["params"]["llm_cost_usd"].is_null());
    assert_eq!(frame["params"]["llm_tokens"], json!(50_000));
    assert_eq!(
        burin_tui_util::agent_config::load_from_path(&config_path)
            .spending_limits()
            .max_tokens,
        Some(50_000)
    );

    let cleared =
        run_command_with_agent_config_path(&mut app, &transport, "/limit off", &config_path)
            .expect("ok")
            .expect("notice");
    assert!(
        cleared.contains("this and future Harn sessions"),
        "{cleared}"
    );
    assert!(app.runtime.spend_limits().is_unset());
    // `/limit off` must persist an EXPLICIT opt-out. Clearing the fields alone
    // would now re-arm the product default ceiling on the next launch, so the
    // stored block has to say `enabled: false` and resolve to no ceiling at all.
    let persisted = burin_tui_util::agent_config::load_from_path(&config_path);
    assert!(!persisted.spending_limits().enabled);
    assert_eq!(
        persisted.resolved_spending_limits(),
        burin_tui_util::agent_config::ResolvedSpendingLimits {
            max_cost_usd: None,
            max_tokens: None,
            // Not `::default()`. The default source is the PRODUCT DEFAULT,
            // which is the uncapped-by-omission state `/limit off` exists to be
            // distinguishable from -- comparing against it would let a run that
            // simply never resolved a ceiling pass as an operator's choice.
            source: burin_tui_util::agent_config::SpendCeilingSource::OptedOut(
                burin_tui_util::agent_config::SpendOptOutOwner::UserConfig,
            ),
        }
    );
    let frame = req_rx.try_recv().expect("clear budget frame");
    assert!(frame["params"]["llm_cost_usd"].is_null());
    assert!(frame["params"]["llm_tokens"].is_null());
}

#[test]
fn slash_limit_active_rearm_failure_does_not_update_hud() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp config root");
    let config_path = temp.path().join("config.json");
    let (transport, req_rx) = ChannelTransport::for_test();
    drop(req_rx);
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());

    let err =
        run_command_with_agent_config_path(&mut app, &transport, "/limit $1.50", &config_path)
            .expect_err("closed channel");
    assert!(
        err.contains("Saved the default for future Harn sessions"),
        "{err}"
    );
    assert!(err.contains("failed to re-arm active Harn budget"), "{err}");
    assert!(
        app.runtime.spend_limits().is_unset(),
        "HUD should not claim enforcement after a failed live re-arm"
    );
    assert_eq!(
        burin_tui_util::agent_config::load_from_path(&config_path)
            .spending_limits()
            .max_cost_usd,
        Some(1.5),
        "the future-session default must survive a live re-arm failure"
    );
}

#[test]
fn slash_limit_rejects_garbage() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let err = run_command(&mut app, &transport, "/limit notanumber").expect_err("bad arg");
    assert!(err.contains("Invalid"), "{err}");
}

// ---- turn cancellation (burin#1460) -----------------------------------
