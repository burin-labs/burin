use super::super::actions::confirm_modal;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_host::McpClientSecretStore;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_render::{ApprovalOption, ApprovalRequest, ApprovalState};
use burin_tui_state::{AgentStatus, MessageRole, Overlay};
use ratatui::crossterm::event::KeyCode;
use serde_json::{json, Value};

#[test]
fn transcript_search_overlay_owns_query_without_mutating_composer() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.composer.insert_str("draft prompt");
    app.open_overlay(Overlay::TranscriptSearch);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('q'))),
        Action::TranscriptSearchQueryChar('q')
    );
    apply_action(&mut app, &transport, Action::TranscriptSearchQueryChar('q')).expect("type query");
    apply_action(&mut app, &transport, Action::TranscriptSearchQueryChar('w')).expect("type query");
    assert_eq!(app.overlay_data.transcript_search.query, "qw");
    assert_eq!(app.composer.text(), "draft prompt");

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Backspace)),
        Action::TranscriptSearchQueryBackspace
    );
    apply_action(&mut app, &transport, Action::TranscriptSearchQueryBackspace)
        .expect("backspace query");
    assert_eq!(app.overlay_data.transcript_search.query, "q");
    assert_eq!(app.composer.text(), "draft prompt");

    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Esc)),
        Action::ModalDismiss
    );
    apply_action(&mut app, &transport, Action::ModalDismiss).expect("dismiss");
    assert_eq!(app.ui.overlay(), Overlay::None);
}

#[test]
fn transcript_search_selection_moves_and_clamps() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "search-session",
        "Search",
        "2026-07-31T00:00:00Z",
    );
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("search-session".to_string());
    for index in 0..3 {
        let text = format!("turn {index}");
        append_canonical_message(dir.path(), "search-session", "user", &text);
        app.timeline.append_message(MessageRole::User, text);
    }
    app.open_overlay(Overlay::TranscriptSearch);
    app.overlay_data.transcript_search.query = "turn".to_string();

    apply_action(&mut app, &transport, Action::TranscriptSearchMove(1)).expect("move");
    apply_action(&mut app, &transport, Action::TranscriptSearchMove(1)).expect("move");
    apply_action(&mut app, &transport, Action::TranscriptSearchMove(1)).expect("move");
    assert_eq!(app.overlay_data.transcript_search.selected, 2);

    apply_action(&mut app, &transport, Action::TranscriptSearchMove(-9)).expect("move");
    assert_eq!(app.overlay_data.transcript_search.selected, 0);
}

#[test]
fn channels_overlay_prepares_catalog_data_from_canonical_session() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_canonical_session(
        dir.path(),
        "sess-1",
        "Channel receipts",
        "2026-06-02T12:00:00.000Z",
    );
    append_canonical_event(
        dir.path(),
        "sess-1",
        "channel_emit_receipt",
        json!({
            "eventId": "evt-a",
            "nameResolved": "deploys",
            "scope": "tenant",
            "scopeId": "t1",
            "payload": { "ok": true },
            "payloadHash": "sha256:abcdef",
            "emittedBy": "agent-x",
            "createdAt": 1_000
        }),
    );
    append_canonical_event(
        dir.path(),
        "sess-1",
        "channel_match_receipt",
        json!({
            "eventId": "evt-a",
            "triggerId": "trig-1",
            "bindingKey": "bind-1",
            "nameResolved": "deploys",
            "scope": "tenant",
            "scopeId": "t1",
            "handlerKind": "pipeline",
            "createdAt": 2_000
        }),
    );

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.open_overlay(Overlay::Channels);

    assert!(app.picker.is_none());
    assert_eq!(
        app.overlay_data.channels.session_id.as_deref(),
        Some("sess-1")
    );
    assert_eq!(app.overlay_data.channels.total_channels, 1);
    assert_eq!(app.overlay_data.channels.total_events, 2);
    let row = app
        .overlay_data
        .channels
        .rows
        .iter()
        .find(|row| row.title == "deploys")
        .expect("deploys channel row");
    assert!(row.detail.contains("emits 1"));
    assert!(row.detail.contains("matches 1"));
    assert!(row.detail.contains("subscribers trig-1"));
}

#[test]
fn channels_overlay_prefers_harn_timeline_nodes() {
    let mut app = App::new_with_project_root("/tmp/no-saved-channel-fallback");
    app.session_id = Some("sess-1".to_string());
    app.harn_timeline
        .replace_snapshot_value(&json!({
            "schemaVersion": 1,
            "query": { "sessionId": "sess-1" },
            "cursor": { "topics": { "lifecycle.channel.audit": 2 } },
            "nodes": [
                {
                    "id": "channel_receipt:evt-a:emit",
                    "category": "channel_audit",
                    "kind": "harn.channel_emit_receipt.v1",
                    "name": "deploys",
                    "status": "recorded",
                    "occurredAtMs": 1_000,
                    "attributes": {
                        "event_id": "evt-a",
                        "name_resolved": "deploys",
                        "emitted_by": "agent-x"
                    },
                    "order": 0
                },
                {
                    "id": "channel_receipt:evt-a:match:trig-1",
                    "category": "channel_audit",
                    "kind": "harn.channel_match_receipt.v1",
                    "name": "deploys",
                    "status": "completed",
                    "occurredAtMs": 2_000,
                    "attributes": {
                        "event_id": "evt-a",
                        "trigger_id": "trig-1",
                        "binding_key": "bind-1"
                    },
                    "links": [
                        {
                            "kind": "channel_emit",
                            "targetId": "channel_receipt:evt-a:emit",
                            "eventId": "evt-a"
                        }
                    ],
                    "order": 1
                }
            ]
        }))
        .expect("harn timeline");

    app.open_overlay(Overlay::Channels);

    assert_eq!(app.overlay_data.channels.total_channels, 1);
    assert_eq!(app.overlay_data.channels.total_events, 2);
    assert!(app
        .overlay_data
        .channels
        .summary
        .as_deref()
        .is_some_and(|summary| summary.contains("Harn timeline")));
    let row = app
        .overlay_data
        .channels
        .rows
        .iter()
        .find(|row| row.title == "deploys")
        .expect("deploys row");
    assert!(row.detail.contains("emits 1"));
    assert!(row.detail.contains("matches 1"));
    assert!(row.detail.contains("subscribers trig-1"));
    assert!(row.detail.contains("recent match evt-a by trig-1"));
    assert!(row
        .detail
        .contains("linked emit channel_receipt:evt-a:emit"));
}

#[cfg(unix)]
#[test]
fn subagents_overlay_prepares_real_state_from_harn_registry() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (fake_harn, args_path, input_path) = fake_harn_capture_script(
        temp.path(),
        r#"{"schemaVersion":1,"ok":true,"data":{"workers":[{"id":"wkr-middle","name":"middle","task":"inspect auth guard","status":"running","session_id":"sess-child","parent_session_id":"sess-parent","metadata":{"workspace_anchor":{"primary":"/workspace/middle"}}}],"status":"all","session_id":"sess-parent"},"error":null,"warnings":[]}"#,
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

    let mut app = App::new_with_project_root(repo_root.to_string_lossy().into_owned());
    app.session_id = Some("sess-parent".to_string());
    app.open_overlay(Overlay::Subagents);

    assert_eq!(app.overlay_data.subagents.total_workers, 1);
    assert_eq!(
        app.overlay_data.subagents.session_id.as_deref(),
        Some("sess-parent")
    );
    let row = app
        .overlay_data
        .subagents
        .rows
        .iter()
        .find(|row| row.handle == "wkr-middle")
        .expect("subagent row");
    assert!(row.detail.contains("status running"));
    assert!(row.detail.contains("anchor /workspace/middle"));
    let argv = std::fs::read_to_string(args_path).expect("captured argv");
    assert!(argv.contains("subagents/list.harn"), "argv:\n{argv}");
    let input: Value =
        serde_json::from_str(&std::fs::read_to_string(input_path).expect("input")).unwrap();
    assert_eq!(input["status"], json!("all"));
    assert_eq!(input["session_id"], json!("sess-parent"));
}

#[test]
fn worker_update_refreshes_open_subagents_overlay() {
    let mut app = App::new_with_project_root("/tmp/no-saved-subagent-fallback");
    app.session_id = Some("sess-parent".to_string());
    app.ui.set_overlay(Overlay::Subagents);

    apply_render_event(
        &mut app,
        &burin_tui_protocol::decode_frame(
            &json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess-parent",
                    "update": {
                        "sessionUpdate": "worker_update",
                        "_meta": {
                            "harn": {
                                "workerId": "wkr-middle",
                                "workerName": "middle",
                                "workerTask": "inspect auth guard",
                                "workerMode": "delegated_stage",
                                "event": "WorkerSuspended",
                                "status": "suspended",
                                "terminal": false,
                                "metadata": {
                                    "session_id": "sess-child",
                                    "parent_session_id": "sess-parent",
                                    "workspace_anchor": {"primary": "/workspace/middle"}
                                },
                                "audit": {"run_id": "run-1"}
                            }
                        }
                    }
                }
            })
            .to_string(),
        ),
    );

    assert_eq!(app.overlay_data.subagents.total_workers, 1);
    assert_eq!(
        app.overlay_data.subagents.session_id.as_deref(),
        Some("sess-parent")
    );
    let row = app
        .overlay_data
        .subagents
        .rows
        .iter()
        .find(|row| row.handle == "wkr-middle")
        .expect("subagent row");
    assert_eq!(row.title, "middle (wkr-middle)");
    assert!(row.detail.contains("status suspended"));
    assert!(row.detail.contains("task inspect auth guard"));
    assert!(row.detail.contains("session sess-child"));
    assert!(row.detail.contains("parent sess-parent"));
    assert!(row.detail.contains("anchor /workspace/middle"));
    assert!(row.detail.contains("verbs resume,cancel"));

    apply_render_event(
        &mut app,
        &burin_tui_protocol::decode_frame(
            &json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess-parent",
                    "update": {
                        "sessionUpdate": "worker_update",
                        "_meta": {
                            "harn": {
                                "workerId": "wkr-middle",
                                "workerName": "middle",
                                "workerTask": "inspect auth guard",
                                "workerMode": "delegated_stage",
                                "event": "WorkerCompleted",
                                "status": "completed",
                                "terminal": true,
                                "metadata": {
                                    "session_id": "sess-child",
                                    "parent_session_id": "sess-parent"
                                }
                            }
                        }
                    }
                }
            })
            .to_string(),
        ),
    );

    assert_eq!(app.overlay_data.subagents.total_workers, 1);
    let row = app
        .overlay_data
        .subagents
        .rows
        .iter()
        .find(|row| row.handle == "wkr-middle")
        .expect("updated subagent row");
    assert!(row.detail.contains("status completed"));
    assert!(!row.detail.contains("verbs "));
}

#[cfg(unix)]
#[test]
fn subagents_cancel_dispatches_harn_control_pipeline() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (fake_harn, args_path, input_path) = fake_harn_capture_script(
        temp.path(),
        r#"{"schemaVersion":1,"ok":true,"data":{"ok":true,"handle":"wkr-middle","cancelled_at":"2026-06-14T00:00:00Z"},"error":null,"warnings":[]}"#,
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

    let notice = run_command(
        &mut app,
        &transport,
        "/subagents cancel wkr-middle --reason stuck",
    )
    .expect("cancel")
    .expect("notice");

    assert!(notice.contains("Hard cancel requested"));
    assert_eq!(app.ui.overlay(), Overlay::Subagents);
    let argv = std::fs::read_to_string(args_path).expect("captured argv");
    assert!(argv.contains("subagents/cancel.harn"), "argv:\n{argv}");
    let input: Value =
        serde_json::from_str(&std::fs::read_to_string(input_path).expect("input")).unwrap();
    assert_eq!(input["handle"], json!("wkr-middle"));
    assert_eq!(input["reason"], json!("stuck"));
}

#[test]
fn subagents_user_takeover_stages_composer_prompt() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.overlay_data.subagents.last_handoff = Some(SubagentHandoffPane {
        handle: "wkr-middle".to_string(),
        status: "stopped".to_string(),
        summary: "middle found the migration guard".to_string(),
        workspace_anchor: Some("/workspace/middle".to_string()),
        budget: Some("24 token(s)".to_string()),
        confidence: Some("78%".to_string()),
        evidence_refs: vec!["worker_snapshot /tmp/wkr-middle.json".to_string()],
        nested: vec![SubagentNestedHandoffRow {
            depth: 1,
            handle: "wkr-leaf".to_string(),
            summary: "leaf checked the nested guard".to_string(),
        }],
    });
    app.ui.set_overlay(Overlay::Subagents);

    let notice = run_command(&mut app, &transport, "/subagents takeover me")
        .expect("takeover")
        .expect("notice");

    assert!(notice.contains("Staged user takeover"));
    assert_eq!(app.ui.overlay(), Overlay::None);
    let text = app.composer.text();
    assert!(text.contains("typed Harn handoff"));
    assert!(text.contains("wkr-leaf"));
    assert!(text.contains("/workspace/middle"));
}

#[test]
fn session_timeline_update_refreshes_open_channels_overlay() {
    let mut app = App::new_with_project_root("/tmp/no-saved-channel-fallback");
    app.session_id = Some("sess-1".to_string());
    app.harn_timeline.reset_for_session("sess-1");
    app.harn_timeline.set_subscription_id("sub-1");
    app.open_overlay(Overlay::Channels);

    apply_render_event(
        &mut app,
        &RenderEvent::Notification {
            method: burin_tui_protocol::method::SESSION_TIMELINE_UPDATE.to_string(),
            params: json!({
                "subscriptionId": "sub-1",
                "update": {
                    "schemaVersion": 1,
                    "cursor": { "topics": { "lifecycle.channel.audit": 3 } },
                    "node": {
                        "id": "channel_receipt:evt-b:emit",
                        "category": "channel_audit",
                        "kind": "harn.channel_emit_receipt.v1",
                        "name": "alerts",
                        "status": "recorded",
                        "occurredAtMs": 3_000,
                        "order": 3,
                        "attributes": {
                            "event_id": "evt-b",
                            "emitted_by": "agent-y"
                        }
                    }
                }
            }),
        },
    );

    assert_eq!(
        app.harn_timeline.cursor().topics["lifecycle.channel.audit"],
        3
    );
    assert_eq!(app.overlay_data.channels.total_channels, 1);
    assert_eq!(app.overlay_data.channels.rows[0].title, "alerts");
    assert!(app.overlay_data.channels.rows[0].detail.contains("emits 1"));
}

#[test]
fn session_timeline_update_ignores_stale_subscription() {
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.harn_timeline.reset_for_session("sess-1");

    assert!(!app.apply_session_timeline_update(&json!({
        "subscriptionId": "old-subscription",
        "update": {
            "schemaVersion": 1,
            "cursor": { "topics": { "lifecycle.channel.audit": 1 } },
            "node": {
                "id": "channel_receipt:evt-stale:emit",
                "category": "channel_audit",
                "kind": "harn.channel_emit_receipt.v1",
                "name": "alerts",
                "status": "recorded"
            }
        }
    })));
    assert!(app.harn_timeline.is_empty());
}

#[test]
fn mcp_auth_required_event_requests_harn_authorize() {
    let _guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_MCP_CLIENT_SECRET_STORE_PATH",
        "HARN_SECRET_NAMESPACE",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    let secret_store = dir.path().join("secrets.json");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::env::set_var("BURIN_MCP_CLIENT_SECRET_STORE_PATH", &secret_store);
    std::env::set_var("HARN_SECRET_NAMESPACE", "harn/test-project");
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("mcp.json"),
        r#"{"mcpServers":{"linear":{"transport":"http","url":"https://mcp.linear.app/mcp","auth":{"client_id":"linear-client","client_secret_id":"mcp/linear-client-secret","scopes":"configured-scope"}}}}"#,
    )
    .unwrap();
    McpClientSecretStore::new(dir.path())
        .set_client_secret("mcp/linear-client-secret", "super-secret")
        .unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let frame = json!({
        "jsonrpc": "2.0",
        "method": "_harn/agentEvent",
        "params": {
            "sessionId": "s1",
            "kind": "mcp_auth_required",
            "server": "linear",
            "resource": "https://mcp.linear.app/mcp",
            "scope": "read write"
        }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    let request = req_rx.try_recv().expect("mcp/authorize request");
    assert_eq!(request["method"], json!("mcp/authorize"));
    assert_eq!(
        request["params"]["url"],
        json!("https://mcp.linear.app/mcp")
    );
    assert_eq!(request["params"]["scope"], json!("read write"));
    assert_eq!(request["params"]["clientId"], json!("linear-client"));
    assert_eq!(request["params"]["clientSecret"], json!("super-secret"));
    assert_eq!(app.pending_mcp_authorize_request_id, Some(1));
}

#[test]
fn approve_remember_adds_tool_to_session_allowlist() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(3);
    let mut state = ApprovalState::new();
    state.move_down(3); // second option = "Approve + remember"
    app.approval = Some(PendingApproval {
        request: ApprovalRequest::with_options(
            "hitl_x",
            "read",
            "read a.rs",
            vec![
                ApprovalOption::approve("allow-once-token", "Allow"),
                ApprovalOption::approve_remember("allow-session-token", "Allow for this session"),
                ApprovalOption::deny("reject-token", "Reject"),
            ],
        ),
        state,
        wire_id: json!(9),
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    confirm_modal(&mut app, &transport).expect("confirm remember");
    assert!(app.is_tool_session_allowed("read"));
    assert!(app.notice_text().unwrap().contains("remembered"));
    let reply = req_rx.try_recv().expect("permission response");
    assert_eq!(
        reply["result"]["outcome"]["optionId"],
        json!("allow-session-token")
    );
}

#[test]
fn reject_always_denies_future_session_requests_without_reprompting() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(3);
    let mut state = ApprovalState::new();
    state.move_down(2);
    app.approval = Some(PendingApproval {
        request: ApprovalRequest::with_options(
            "hitl_x",
            "run",
            "run command",
            vec![
                ApprovalOption::approve("allow-token", "Allow"),
                ApprovalOption::deny_remember("reject-session-token", "Reject for this session"),
            ],
        ),
        state,
        wire_id: json!(9),
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    confirm_modal(&mut app, &transport).expect("confirm remembered denial");
    assert!(app.is_tool_session_denied("run"));
    let first_reply = req_rx.try_recv().expect("selected rejection response");
    assert_eq!(
        first_reply["result"]["outcome"]["optionId"],
        json!("reject-session-token")
    );

    let next_request = json!({
        "jsonrpc": "2.0",
        "id": 10,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_10", "t2", "run", json!({}))
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &burin_tui_engine::LocalHostResponder,
        true,
        &next_request,
        &mut |_| Ok(()),
    )
    .expect("remembered denial request");

    assert!(app.approval.is_none());
    let second_reply = req_rx.try_recv().expect("automatic rejection response");
    assert_eq!(second_reply["id"], json!(10));
    assert_eq!(
        second_reply["result"]["outcome"]["optionId"],
        json!("reject-token")
    );
}

/// Seed a canonical session row that records the route it ran on, the way a
/// settled interactive turn does.
fn write_session_with_recorded_route(
    root: &std::path::Path,
    id: &str,
    provider: &str,
    model: &str,
) {
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &root.to_string_lossy(),
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id: id,
            parent_session_id: None,
            title: Some("recorded route"),
            provider,
            model,
            source: "test",
        },
    )
    .expect("seed canonical session");
}

fn resume_catalog_fixture(root: &std::path::Path) {
    write_provider_catalog(
        root,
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
                    "provider": "fixture",
                    "context_window": 128000,
                    "tier": "small"
                }
            ],
            "aliases": []
        }),
    );
}

/// #6309: the model a conversation ran on is persisted and shown in the picker,
/// but resuming used to route the next turn at the ambient startup default.
/// Assert the effective route on the shared host controls — the value
/// `runtime.pipeline_input` echoes as `selected_model` — not the header text.
#[test]
fn resumed_session_routes_to_the_model_it_ran_on() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    resume_catalog_fixture(dir.path());
    write_session_with_recorded_route(dir.path(), "sess-resume", "fixture", "fixture-fast-2026");

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    // The startup default this session must not silently fall back to.
    app.host_session_controls
        .set_selected_model("startup", "startup-default", 32_000, None);

    app.adopt_loaded_session_snapshot("sess-resume", &json!({}));

    let selection = app.host_session_controls.selected_model();
    assert_eq!(selection.provider, "fixture");
    assert_eq!(selection.model, "fixture-fast-2026");
    assert_eq!(selection.context_window, Some(128_000));
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
}

/// bc#9660: the header's session cost restarted at $0 on `--continue` while
/// Harn charges the whole session's spend against its cap. Harn records that
/// spend on the session row; a resumed session starts from it, and this
/// process's calls add to it rather than replace it.
#[test]
fn resumed_session_header_starts_from_the_spend_harn_recorded() {
    use harn_session_store::{SessionStore, SqliteSessionStore, UpdateSession};

    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_session_with_recorded_route(dir.path(), "sess-spent", "fixture", "fixture-fast-2026");
    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(
            &dir.path().to_string_lossy(),
        ),
    )
    .expect("open canonical session store");
    tokio::runtime::Runtime::new()
        .expect("runtime")
        .block_on(store.update(
            "sess-spent",
            UpdateSession {
                usage_cost_usd_micros: Some(1_270_000),
                ..UpdateSession::default()
            },
        ))
        .expect("record the session's spend");

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.adopt_loaded_session_snapshot("sess-spent", &json!({}));
    assert!(
        (app.runtime.total_cost_usd() - 1.27).abs() < 1e-9,
        "header cost after resume: {}",
        app.runtime.total_cost_usd()
    );

    // The first call in this process reports Harn's in-process total.
    app.runtime.begin_turn_usage();
    app.runtime.sync_usage_totals_from_turn(100, 20, 0, 0, 0.06);
    assert!(
        (app.runtime.total_cost_usd() - 1.33).abs() < 1e-9,
        "header cost after the first resumed call: {}",
        app.runtime.total_cost_usd()
    );
}

/// A recorded route this build no longer offers must degrade to the current
/// model and say so — never reroute to some other provider. `resolve_from_catalog`
/// passes an unknown `provider:model` pair through to local Ollama, which is
/// right for a selector a user just typed and wrong for a recorded route.
#[test]
fn resumed_session_keeps_current_model_when_the_recorded_route_is_gone() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    resume_catalog_fixture(dir.path());
    write_session_with_recorded_route(dir.path(), "sess-gone", "ghost-provider", "ghost-1");

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.host_session_controls
        .set_selected_model("fixture", "fixture-fast-2026", 128_000, None);

    app.adopt_loaded_session_snapshot("sess-gone", &json!({}));

    let selection = app.host_session_controls.selected_model();
    assert_eq!(selection.provider, "fixture");
    assert_eq!(selection.model, "fixture-fast-2026");
    assert_eq!(selection.context_window, Some(128_000));
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    let notice = app.notice_text().expect("a gone route is reported once");
    assert!(
        notice.contains("ghost-provider/ghost-1"),
        "notice must name the route it could not restore: {notice}"
    );
}

/// bc#8980: a tool-format override reaches the notice line in product words,
/// and never the composer.
///
/// Harn emits this as a typed event and ALSO writes its own composed line to
/// stderr, which names wire concerns a person is not being asked to decide
/// anything about. The surface takes the facts from the typed event and says
/// the consequence instead.
///
/// The composer assertion is the part that matters most: the reported symptom
/// was the diagnostic occupying the one row reserved for input. A notice that
/// is correct while the composer is still taken over would pass a test that
/// only checked the notice.
#[test]
fn a_tool_format_override_reaches_the_notice_line_and_not_the_composer() {
    for (steered, expected) in [
        (
            true,
            "devstral-small-2:24b does not support the way your settings ask for tool calls, so Burin is using the way it does.",
        ),
        (
            false,
            "devstral-small-2:24b is set to make tool calls a way it is not measured to handle well. Some tool calls may not work.",
        ),
    ] {
        let (transport, _req_rx) = ChannelTransport::for_test();
        let responder = burin_tui_engine::LocalHostResponder::new();
        let mut app = App::new();
        let frame = json!({
            "jsonrpc": "2.0",
            "method": "_harn/agentEvent",
            "params": {
                "sessionId": "s1",
                "kind": "tool_format_override",
                "provider": "ollama",
                "model": "devstral-small-2:24b",
                "requested_format": "json",
                "recommended_format": "native",
                "catalog_parity": "unknown",
                "steered": steered
            }
        })
        .to_string();

        handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
            Ok(())
        })
        .expect("frame");

        assert_eq!(app.ui.notice().map(|notice| notice.text.clone()), Some(expected.to_string()));
        // The wire vocabulary stays in the diagnostics.
        for wire_word in ["tool_format", "parity", "recommended native"] {
            assert!(
                !expected.contains(wire_word),
                "the notice must not carry `{wire_word}`: {expected}"
            );
        }
        assert!(
            app.composer.is_empty(),
            "the composer must still be the person's input row, not a diagnostic"
        );

        // WHAT THE SCREEN SHOWS. A notice held in state proves nothing about
        // the row the person reads, and the reported symptom was about a row.
        let render_config = burin_tui_render::RenderConfig::default();
        let mut model = app.view();
        model.build_identity = "";
        let mut terminal = ratatui::Terminal::new(ratatui::backend::TestBackend::new(140, 20))
            .expect("test terminal");
        terminal
            .draw(|f| {
                let _ = crate::view::draw(f, &model, &render_config);
            })
            .expect("draw");
        let buffer = terminal.backend().buffer();
        let mut screen = String::new();
        for y in 0..buffer.area.height {
            for x in 0..buffer.area.width {
                screen.push_str(buffer[(x, y)].symbol());
            }
            screen.push('\n');
        }
        eprintln!("[bc8980 steered={steered}] screen:\n{screen}");
        let flattened: String = screen.split_whitespace().collect::<Vec<_>>().join(" ");
        let wanted: String = expected.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flattened.contains(&wanted),
            "the notice must reach the screen, not only the state: {screen}"
        );
        assert!(
            flattened.contains("Type a task, or / for commands"),
            "the composer must still offer its own row: {screen}"
        );
    }
}

/// A capture that cannot write its log must not be a capture that says nothing.
///
/// If the diagnostics log cannot be opened the descriptor is still taken, so
/// the defect stays fixed, but the notes are then held only in memory and lost
/// when the session ends. Saying nothing would leave the person believing they
/// are being kept — absence reading as success, which is the same shape as the
/// defect this whole change exists to remove.
#[test]
fn a_degraded_runtime_diagnostics_log_says_so_and_leaves_the_composer_alone() {
    let expected = crate::runtime_stderr::degraded_notice(
        "/nope/runtime-notes.log could not be opened: Not a directory (os error 20)",
    );

    let mut app = App::new();
    app.set_ui_notice_sticky(Some(expected.clone()));

    let render_config = burin_tui_render::RenderConfig::default();
    let mut model = app.view();
    model.build_identity = "";
    let mut terminal =
        ratatui::Terminal::new(ratatui::backend::TestBackend::new(140, 20)).expect("test terminal");
    terminal
        .draw(|f| {
            let _ = crate::view::draw(f, &model, &render_config);
        })
        .expect("draw");
    let buffer = terminal.backend().buffer();
    let mut screen = String::new();
    for y in 0..buffer.area.height {
        for x in 0..buffer.area.width {
            screen.push_str(buffer[(x, y)].symbol());
        }
        screen.push('\n');
    }
    let flattened: String = screen.split_whitespace().collect::<Vec<_>>().join(" ");

    let wanted: String = "Notes from the agent runtime are being kept only until this session ends"
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    assert!(
        flattened.contains(&wanted),
        "a session whose diagnostics are not reaching disk must say so: {screen}"
    );
    assert!(
        flattened.contains("Type a task, or / for commands"),
        "the composer must still offer its own row: {screen}"
    );
    // Plain words on the primary surface: the mechanism belongs in the log.
    for jargon in ["stderr", "fd 2", "descriptor"] {
        assert!(
            !expected.contains(jargon),
            "the notice must not carry `{jargon}`: {expected}"
        );
    }
}
