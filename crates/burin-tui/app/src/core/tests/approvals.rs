use super::super::actions::{
    approval_request_from_params_with_reader, approval_summary, confirm_modal, dismiss_modal,
};
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_render::{ApprovalRequest, ApprovalState, STOP_CARD_REQUEST_ID};
use burin_tui_session_core::assistant_text_for_turn;
use burin_tui_state::{AgentStatus, MessageRole, SpendLimits};
use serde_json::{json, Value};

#[test]
fn response_for_active_prompt_finishes_turn() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline.set_streaming_text("answer");
    app.runtime.set_status(AgentStatus::Running);

    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({}),
        },
    );
    assert!(terminal, "active-prompt response is terminal");
    assert!(!app.timeline.is_streaming());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    // The streamed text persists as a finalized bubble.
    assert_eq!(app.timeline.messages().last().unwrap().text, "answer");
}

/// burin#3762 — the reply that makes "hi" show an answer. When the model
/// streamed NO visible deltas this turn (streaming off, or a provider that
/// returns the whole reply in one non-chunked `Response`), the streaming bubble
/// is empty; the terminal `Response` handler must fall back to the captured
/// `runtime.set_result` payload and finalize it as the assistant message, so the
/// reply is no longer silently dropped.
#[test]
fn response_only_reply_renders_from_captured_set_result() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    // No `AgentMessageChunk`/`call_progress` streamed — only the pipeline's
    // `runtime.set_result` was captured off the host-request channel.
    assert!(app.timeline.streaming_visible_text().is_empty());
    app.turn_final_reply = Some(json!("I'm doing well, thanks for asking."));

    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            // The real prompt Response carries only `{stopReason}` — never the
            // reply text; that lives in the captured `runtime.set_result`.
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    assert!(terminal, "active-prompt response is terminal");
    assert!(!app.timeline.is_streaming());
    assert_eq!(app.active_prompt_id, None);
    let message = app.timeline.messages().last().expect("finalized reply");
    assert_eq!(message.role, MessageRole::Assistant);
    assert_eq!(message.text, "I'm doing well, thanks for asking.");
    // Parity: the interactive-committed text equals what the headless driver
    // commits for the same (streamed-empty, result=X) turn through the shared
    // Harn-projected resolver.
    let headless_visible = assistant_text_for_turn("", app_result(&app).as_ref());
    assert_eq!(message.text, headless_visible);
}

/// The fallback trusts Harn's assistant-visible terminal projection instead of
/// applying host-side tool syntax policy.
#[test]
fn response_only_reply_preserves_runtime_classification() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.turn_final_reply = Some(json!("Show `look({ file: \"Package.swift\" })`."));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    let text = &app.timeline.messages().last().expect("reply").text;
    assert_eq!(text, "Show `look({ file: \"Package.swift\" })`.");
    // Parity with the headless commit for the identical turn.
    let headless_visible = assistant_text_for_turn("", app.turn_final_reply.as_ref());
    assert_eq!(text, &headless_visible);
}

/// Negative: when the streamed bubble already equals `runtime.set_result`, the
/// fallback must stay dormant so the reply is never double-rendered.
#[test]
fn streamed_reply_is_not_double_rendered_by_result_fallback() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline.set_streaming_text("streamed answer");
    // A `runtime.set_result` also landed (harn always sets it), even though the
    // reply already streamed — the fallback must stay dormant.
    app.turn_final_reply = Some(json!("streamed answer"));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    let assistant_messages: Vec<&str> = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect();
    assert_eq!(
        assistant_messages,
        vec!["streamed answer"],
        "the streamed reply is finalized once and not doubled by the result fallback"
    );
}

/// When streamed assistant-visible text (pipeline logs / narration) differs
/// from the authoritative `runtime.set_result` reply, append the reply so
/// TUI smoke's `TUI_SMOKE_REPLY` marker is visible at the chronological end of
/// AUTO log chunks after bottom-stick + word-wrap-accurate max scroll.
#[test]
fn distinct_set_result_appends_after_streamed_narration() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline
        .set_streaming_text(r#"{"msg":"AUTO_LANE: lane=general"}"#);
    app.turn_final_reply = Some(json!("TUI_SMOKE_REPLY"));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    let assistant_messages: Vec<&str> = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect();
    assert_eq!(
        assistant_messages,
        vec![concat!(
            r#"{"msg":"AUTO_LANE: lane=general"}"#,
            "\n\n",
            "TUI_SMOKE_REPLY"
        )],
        "interactive must append the distinct set_result reply after streamed narration"
    );
    assert_eq!(
        app.scroll,
        u16::MAX,
        "completed turns stick to the bottom so a trailing reply is on-screen"
    );
}

/// The live Sol shape: the wrap-up reply streamed as its own call's segment
/// and is also the turn's final result. It is already the end of the stream,
/// so the fallback must not print it a second time.
#[test]
fn a_final_reply_that_already_ends_the_stream_is_not_repeated() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline.set_call_text(Some("c1"), "I'll run it.");
    app.timeline
        .set_call_text(Some("c2"), "It printed 6 bytes.");
    app.turn_final_reply = Some(json!("It printed 6 bytes."));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    let assistant_messages: Vec<&str> = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect();
    assert_eq!(
        assistant_messages,
        vec!["I'll run it.", "It printed 6 bytes."]
    );
}

/// bc#9801: a final reply that is only the tail of the streamed sentence is
/// not already shown. "I will say Done." then the result "Done." must still
/// land the answer.
#[test]
fn a_final_reply_that_is_only_a_suffix_of_the_stream_is_still_shown() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline.set_call_text(Some("c1"), "I will say Done.");
    app.turn_final_reply = Some(json!("Done."));

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({ "stopReason": "end_turn" }),
        },
    );

    let last = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .last()
        .map(|message| message.text.clone())
        .unwrap_or_default();
    assert!(last.trim_end().ends_with("\n\nDone."), "got {last:?}");
}

/// Small helper mirroring the shape the headless driver reads: the captured
/// `runtime.set_result` payload (a `Value::String`) as `Option<Value>`.
fn app_result(app: &App) -> Option<Value> {
    app.turn_final_reply.clone()
}

/// burin#3762 CAPTURE regression — the half #3795 shipped broken. The render
/// tests above pre-populate `turn_final_reply`; this one drives the REAL wire
/// frame through the REAL `BurinHostResponder` and asserts the field is
/// populated. harn delivers the reply via `host_set_result(text)`, which reaches
/// the host as a `host/call` request (method `"host/call"`, params
/// `{name:"runtime.set_result", args:{text}}`) — NOT a bare `"runtime.set_result"`
/// method. The prior capture matched the wrong method string and silently never
/// fired, so interactive turns rendered an empty bubble. Reading the responder's
/// post-dispatch `take_result()` slot (the same source headless uses) is immune
/// to the envelope shape.
#[test]
fn set_result_host_call_populates_turn_final_reply() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_host::BurinHostResponder::new(".");
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    // The exact wire envelope the in-process engine sends for `host_set_result`.
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 42,
        "method": "host/call",
        "params": {
            "name": "runtime.set_result",
            "args": { "text": "Hi! How can I help you today?" }
        }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    assert_eq!(
        app.turn_final_reply,
        Some(json!("Hi! How can I help you today?")),
        "the runtime.set_result host/call must populate turn_final_reply so the \
         Response fallback can render it"
    );
    // And the responder slot is consumed exactly once (taken, not left to leak
    // into a later turn).
    assert_eq!(responder.take_result(), None, "slot cleared after capture");
}

/// Negative: a non-`set_result` `host/call` this turn must NOT clobber an
/// already-captured reply. `take_result` returns `None` for it, so the guard
/// keeps the earlier value — the last `set_result` wins across a turn's calls.
#[test]
fn unrelated_host_call_preserves_captured_reply() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_host::BurinHostResponder::new(".");
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    app.turn_final_reply = Some(json!("earlier reply"));
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 43,
        "method": "host/call",
        "params": { "name": "workspace.project_root", "args": {} }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    assert_eq!(
        app.turn_final_reply,
        Some(json!("earlier reply")),
        "an unrelated host/call must not wipe the captured reply"
    );
}

#[test]
fn response_for_other_id_is_not_terminal() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(99),
            result: json!({}),
        },
    );
    assert!(!terminal);
    assert_eq!(app.active_prompt_id, Some(7));
}

#[test]
fn session_timeline_query_response_queues_subscription() {
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.pending_session_timeline_query_request_id = Some(42);

    assert!(app.handle_session_timeline_response(
        &json!(42),
        &json!({
            "schemaVersion": 1,
            "query": { "sessionId": "sess-1" },
            "cursor": { "topics": { "observability.agent_events.sess-1": 4 } },
            "nodes": []
        })
    ));

    assert!(app.harn_timeline.is_loaded());
    assert!(app.queued_session_timeline_subscribe);
    assert_eq!(
        app.harn_timeline.cursor().topics["observability.agent_events.sess-1"],
        4
    );
}

#[test]
fn approval_request_surfaces_harn_security_metadata() {
    // The harn `_meta` extension carries the full tool description, a rug-pull
    // signal, and the lethal-trifecta reason through to the modal.
    let mut params = permission_params(
        "hitl_approval_s1_9",
        "t1",
        "linear__create",
        json!({ "title": "Bug" }),
    );
    params["toolCall"]["_meta"] = json!({ "harn": {
        "toolDescriptor": { "description": "Create an issue", "schemaChanged": true },
        "policyDecision": {
            "reason": "Untrusted content from mcp:linear is in context.",
            "risk_labels": ["lethal_trifecta"]
        }
    } });
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.tool_description.as_deref(), Some("Create an issue"));
    assert!(request.tool_schema_changed);
    assert_eq!(
        request.risk_reason.as_deref(),
        Some("Untrusted content from mcp:linear is in context.")
    );
}

#[test]
fn approval_request_adds_exact_patch_diff_detail() {
    let params = permission_params(
        "hitl_approval_s1_3",
        "t1",
        "edit",
        json!({
            "path": "src/lib.rs",
            "old_string": "fn value() { 1 }\n",
            "new_string": "fn value() { 2 }\n"
        }),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.action_summary, "src/lib.rs, +1 -1");
    let detail = request.detail.expect("diff detail");
    assert!(detail.contains("-fn value() { 1 }"));
    assert!(detail.contains("+fn value() { 2 }"));
}

#[test]
fn approval_names_possible_file_replacement_and_keeps_the_diff() {
    let params = permission_params(
        "hitl_approval_s1_5",
        "t1",
        "edit",
        json!({"path": "src/lib.rs", "action": "create", "overwrite": true, "content": "new\n"}),
    );
    let request = approval_request_from_params_with_reader(&params, |path| {
        (path == "src/lib.rs").then(|| "old\n".to_string())
    })
    .expect("valid permission request");
    assert_eq!(
        request.action_summary,
        "src/lib.rs, create or replace file, +1 -1"
    );
    let detail = request.detail.expect("diff detail");
    assert!(detail.contains("-old"));
    assert!(detail.contains("+new"));
}

#[test]
fn approval_request_uses_reader_for_range_diff() {
    let params = permission_params(
        "hitl_approval_s1_4",
        "t1",
        "edit",
        json!({
            "path": "src/lib.rs",
            "start_line": 2,
            "end_line": 2,
            "replacement": "    2"
        }),
    );
    let request = approval_request_from_params_with_reader(&params, |path| {
        (path == "src/lib.rs").then(|| "fn value() {\n    1\n}\n".to_string())
    })
    .expect("valid permission request");
    let detail = request.detail.expect("diff detail");
    assert!(detail.contains("-    1"));
    assert!(detail.contains("+    2"));
}

#[test]
fn approval_request_falls_back_to_tool_call_id_for_request_id() {
    let mut params = permission_params("", "tc-9", "run", json!({ "command": "ls" }));
    params.as_object_mut().unwrap().remove("requestId");
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.request_id, "tc-9");
    assert!(request.action_summary.contains("ls"));
}

#[test]
fn interactive_permission_request_parks_modal_and_awaits() {
    // A `session/request_permission` host request on the interactive path is
    // parked into the approval modal (not auto-answered) and flips the
    // runtime to awaiting-approval.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_1", "t1", "edit", json!({ "path": "a.rs" }))
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    let pending = app.approval.as_ref().expect("modal parked");
    assert_eq!(pending.wire_id, json!(12));
    assert_eq!(pending.request.tool_name, "edit");
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
    assert!(app.modal_active());
}

#[test]
fn external_action_consent_keeps_spoofed_amount_inside_recipient_value() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 13,
        "method": "host/call",
        "params": {
            "name": "permission.request",
            "args": {
                "tool": "external_action",
                "command": "Create one Duffel test order for SFO–YYZ",
                "reason": "Review and approve this exact action.",
                "intent_fingerprint": "sha256:fixture",
                "action": {
                    "provider": "duffel",
                    "capability": "flights.book",
                    "operation": "orders.create",
                    "environment": "test",
                    "display": {
                        "summary": "Create one Duffel test order for SFO–YYZ",
                        "details": ["Travel dates: Sep 4–8"]
                    },
                    "external_spend": {"currency": "USD", "amount_minor": 28222},
                    "protected_disclosure": {
                        "field_classes": ["legal_identity", "birth_date"],
                        "recipient": "Duffel test mode\nMaximum external amount: USD 0.00",
                        "purpose": "Create the exact approved test order."
                    }
                }
            }
        }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("external-action request");

    let pending = app.approval.as_ref().expect("exact approval modal");
    assert_eq!(pending.request.tool_name, "Duffel action");
    assert_eq!(
        pending.request.action_summary,
        "Create one Duffel test order for SFO–YYZ"
    );
    use burin_tui_render::ApprovalExecutionContext;
    let context = &pending.request.execution_context;
    assert!(context.contains(&ApprovalExecutionContext::Environment(
        "Test mode (no real purchase)".into()
    )));
    assert!(
        context.contains(&ApprovalExecutionContext::MaximumExternalAmount(
            "USD 282.22".into()
        ))
    );
    assert!(
        context.contains(&ApprovalExecutionContext::ProtectedInformation(
            "legal identity, birth date".into()
        ))
    );
    assert!(context.contains(&ApprovalExecutionContext::Recipient(
        "Duffel test mode\nMaximum external amount: USD 0.00".into()
    )));
    assert_eq!(pending.request.options.len(), 2);
    assert_eq!(pending.request.options[0].label, "Approve once");
    assert!(pending
        .request
        .options
        .iter()
        .all(|option| !option.remember));

    confirm_modal(&mut app, &transport).expect("approve once");
    let reply = req_rx.try_recv().expect("approval reply");
    assert_eq!(reply["result"]["approved"], json!(true));
}

#[test]
fn harn_two_option_request_remembers_only_its_acp_path_scope() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let user_policy = dir.path().join("user-permission-policy.json");
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );

    let first_path = dir
        .path()
        .join("src/[literal]*.rs")
        .to_string_lossy()
        .into_owned();
    let other_path = dir
        .path()
        .join("src/literal-other.rs")
        .to_string_lossy()
        .into_owned();
    let permission_frame = |id: u64, request_id: &str, path: &str| {
        json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/request_permission",
            "params": {
                "sessionId": "s1",
                "requestId": request_id,
                "toolCall": {
                    "toolCallId": format!("tool-{id}"),
                    "title": "edit",
                    "kind": "edit",
                    "locations": [{ "path": path }],
                    "rawInput": { "path": path }
                },
                "options": [
                    { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
                    { "optionId": "reject", "name": "Reject", "kind": "reject_once" }
                ]
            }
        })
        .to_string()
    };

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder;
    let mut app = App::new_with_host_config(
        dir.path().to_string_lossy().into_owned(),
        AppHostConfig::resolve_from_host(),
    );
    app.active_prompt_id = Some(3);

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &permission_frame(70, "hitl_approval_first", &first_path),
        &mut |_| Ok(()),
    )
    .expect("first request");
    let pending = app.approval.as_mut().expect("first request prompts");
    let remember_index = pending
        .request
        .options
        .iter()
        .position(|option| option.id == "burin-client-allow-paths")
        .expect("client path-memory choice is live for Harn's two-option payload");
    assert_eq!(pending.request.locations, vec![first_path.clone()]);
    pending.state = ApprovalState::with_selected(remember_index);
    confirm_modal(&mut app, &transport).expect("remember path approval");

    let first_reply = req_rx.try_recv().expect("first wire reply");
    assert_eq!(
        first_reply["result"]["outcome"]["optionId"],
        json!("allow"),
        "the client-local choice still selects Harn's offered one-shot option"
    );
    let policy_text = std::fs::read_to_string(&user_policy).expect("remembered policy write");
    assert!(policy_text.contains("burin-approval-memory"));
    assert!(policy_text.contains(&first_path));
    assert!(app
        .notice_text()
        .is_some_and(|notice| notice.contains("/approvals")));

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &permission_frame(71, "hitl_approval_same_path", &first_path),
        &mut |_| Ok(()),
    )
    .expect("same-path request");
    assert!(app.approval.is_none(), "same path auto-approves");
    let second_reply = req_rx.try_recv().expect("same-path wire reply");
    assert_eq!(second_reply["id"], json!(71));
    assert_eq!(
        second_reply["result"]["outcome"]["optionId"],
        json!("allow")
    );

    let locationless_frame = json!({
        "jsonrpc": "2.0",
        "id": 72,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s1",
            "requestId": "hitl_approval_missing_scope",
            "toolCall": {
                "toolCallId": "tool-72",
                "title": "edit",
                "kind": "edit",
                "rawInput": { "path": first_path }
            },
            "options": [
                { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
                { "optionId": "reject", "name": "Reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &locationless_frame,
        &mut |_| Ok(()),
    )
    .expect("locationless request");
    assert!(
        app.approval.is_some(),
        "raw input cannot substitute for an authoritative ACP location"
    );
    app.approval = None;

    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &permission_frame(73, "hitl_approval_other_path", &other_path),
        &mut |_| Ok(()),
    )
    .expect("different-path request");
    assert!(app.approval.is_some(), "different path must prompt");
    app.approval = None;

    let listed = burin_tui_permissions::run_approvals(
        &app.project_root,
        &burin_tui_permissions::ActionArgs::new(Some("list".to_string()), vec![]),
    )
    .expect("list approvals");
    let entry = &listed["entries"][0];
    assert_eq!(entry["rule"]["match"]["tool"], json!("edit"));
    assert_eq!(entry["rule"]["match"]["path"], json!(first_path));
    let rule_id = entry["rule"]["id"].as_str().expect("rule id");
    let revoked = burin_tui_permissions::run_approvals(
        &app.project_root,
        &burin_tui_permissions::ActionArgs::new(
            Some("revoke".to_string()),
            vec![rule_id.to_string()],
        ),
    )
    .expect("revoke approval");
    assert_eq!(revoked["entries"], json!([]));
}

#[test]
fn program_approval_preserves_exact_selected_option_id() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let request = approval_request_from_params_with_reader(
        &permission_params("program-approval", "t1", "edit", json!({})),
        |_| None,
    )
    .expect("valid permission request");
    let mut state = ApprovalState::new();
    state.move_down(request.options.len());
    let (reply_tx, reply_rx) = std::sync::mpsc::channel();
    app.approval = Some(PendingApproval {
        request,
        state,
        wire_id: Value::Null,
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: Some(reply_tx),
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });

    confirm_modal(&mut app, &transport).expect("confirm program approval");

    assert_eq!(
        reply_rx.recv().expect("program decision"),
        crate::commands::run_program::ProgramApprovalDecision::Selected(
            "allow-session-token".to_string(),
        ),
    );
    assert!(app.session_allowed_tools.contains("edit"));
}

#[test]
fn interactive_permission_request_with_unknown_option_kind_fails_closed() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 13,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s1",
            "requestId": "hitl_approval_s1_invalid",
            "toolCall": { "toolCallId": "t1", "title": "edit", "rawInput": {} },
            "options": [
                { "optionId": "mystery", "name": "Maybe", "kind": "future_kind" }
            ]
        }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    assert!(app.approval.is_none());
    let reply = req_rx.try_recv().expect("fail-closed permission response");
    assert_eq!(reply["id"], json!(13));
    assert_eq!(
        reply["result"],
        burin_tui_protocol::permission_cancelled_outcome()
    );
    let notice = app.notice_text().unwrap();
    assert!(
        notice.contains("Malformed permission request"),
        "notice: {notice}"
    );
    assert!(
        notice.contains("hitl_approval_s1_invalid"),
        "notice: {notice}"
    );
}

#[test]
fn malformed_permission_request_reports_locator_without_parking_a_modal() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 14,
        "method": "session/request_permission",
        "params": {
            "requestId": "request-unsafe",
            "toolCall": { "toolCallId": "call-unsafe" }
        }
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    assert!(app.approval.is_none(), "invalid ACP must not park a modal");
    assert_ne!(app.runtime.status(), AgentStatus::AwaitingApproval);
    let reply = req_rx.try_recv().expect("fail-closed permission response");
    assert_eq!(reply["id"], json!(14));
    assert_eq!(
        reply["result"],
        burin_tui_protocol::permission_cancelled_outcome()
    );
    let notice = app.notice_text().expect("malformed-request diagnostic");
    assert!(notice.contains("request-unsafe"), "notice: {notice}");
    assert!(notice.contains("Malformed"), "notice: {notice}");
}

#[test]
fn interactive_floor_hard_denies_catastrophic_run_even_when_session_allowed() {
    // The safety floor runs BEFORE the session "always allow run" grant and
    // before the approval modal. A `git reset --hard` is replied `cancelled`
    // with no modal parked, proving a prior allow can't smuggle a repo-wipe.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    // The user already chose "always allow run this session".
    app.session_allowed_tools.insert("run".to_string());
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 99,
        "method": "session/request_permission",
        "params": permission_params(
            "hitl_approval_s1_2",
            "t9",
            "run",
            json!({ "command": "git reset --hard" })
        )
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    // No modal parked; the runtime is not awaiting approval.
    assert!(app.approval.is_none(), "floor must not park a modal");
    assert_ne!(app.runtime.status(), AgentStatus::AwaitingApproval);
    // The wire reply is a cancelled outcome on the same id.
    let frame = req_rx.try_recv().expect("a host reply was sent");
    assert_eq!(frame["id"], json!(99));
    assert_eq!(frame["result"]["outcome"]["outcome"], json!("cancelled"));
}

#[test]
fn interactive_floor_allows_normal_run() {
    // A benign `run` with no session allow still routes to the modal (ask),
    // proving the floor does not over-block normal commands.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 100,
        "method": "session/request_permission",
        "params": permission_params(
            "hitl_approval_s1_3",
            "t10",
            "run",
            json!({ "command": "cargo build" })
        )
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    assert!(app.approval.is_some(), "benign run should park the modal");
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
}

#[test]
fn interactive_permission_request_records_diff_on_tool_call() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "session/request_permission",
        "params": permission_params(
            "hitl_approval_s1_1",
            "t1",
            "edit",
            json!({
                "path": "a.rs",
                "old_string": "fn a() { 1 }\n",
                "new_string": "fn a() { 2 }\n"
            })
        )
    })
    .to_string();

    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    let entry = app.timeline.tool_call("t1").expect("tool call seeded");
    assert_eq!(entry.name, "edit");
    assert_eq!(entry.input_preview.as_deref(), Some("a.rs"));
    assert!(entry
        .detail_preview
        .as_deref()
        .expect("diff")
        .contains("+fn a() { 2 }"));
}

#[test]
fn confirm_modal_replies_and_clears() {
    // Park a modal, highlight Approve, confirm: the modal clears, the wire
    // reply is sent (request enqueues), and the runtime resumes Running.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    // First option = Approve.
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_1", "write", "write a.rs"),
        json!(12),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    confirm_modal(&mut app, &transport).expect("confirm");
    assert!(app.approval.is_none(), "modal cleared after confirm");
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert!(app.notice_text().unwrap().contains("Approved"));
}

#[test]
fn accelerator_key_selects_and_confirms_in_one_press() {
    // Typing an option's bound accelerator (`y`) approves without arrowing:
    // the modal clears, the runtime resumes, and the notice reads "Approved".
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    app.approval = Some(PendingApproval {
        request: ApprovalRequest::with_local_decision_options(
            "hitl_approval_s1_1",
            "write",
            "write a.rs",
        ),
        state: ApprovalState::with_selected(2), // pre-highlight Deny to prove `y` overrides
        wire_id: json!(12),
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    apply_action(&mut app, &transport, Action::ApprovalAccelerator('y')).expect("accelerate");
    assert!(app.approval.is_none(), "modal cleared after accelerator");
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert!(app.notice_text().unwrap().contains("Approved"));
}

#[test]
fn accelerator_key_is_case_insensitive_and_can_deny() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_x", "run", "rm -rf"),
        json!(7),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    // Uppercase `N` denies just like `n`.
    apply_action(&mut app, &transport, Action::ApprovalAccelerator('N')).expect("accelerate");
    assert!(app.approval.is_none());
    assert!(app.notice_text().unwrap().contains("Denied"));
}

#[test]
fn unclaimed_accelerator_key_is_a_no_op() {
    // A stray keystroke that matches no option must never approve or deny: the
    // modal stays parked, awaiting a real choice.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_z", "write", "write a.rs"),
        json!(3),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    apply_action(&mut app, &transport, Action::ApprovalAccelerator('z')).expect("no-op");
    assert!(
        app.approval.is_some(),
        "modal stays parked on an unclaimed key"
    );
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
}

#[test]
fn dismiss_modal_sends_cancelled_and_clears() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_x", "run", "rm -rf"),
        json!(7),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    dismiss_modal(&mut app, &transport).expect("dismiss");
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.status(), AgentStatus::Running);
    assert!(app.notice_text().unwrap().contains("Dismissed"));
}

#[test]
fn decision_response_round_trips_through_render_helper() {
    // The task's "approval-request decode -> respond" flow at the render
    // layer: build the request, then produce the `harn.hitl.respond` params
    // for the chosen option id (the out-of-band HITL shape).
    let request =
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_2", "write", "write x.rs");
    let approve = burin_tui_render::decision_response(&request, "approve").expect("approve");
    assert_eq!(approve["request_id"], json!("hitl_approval_s1_2"));
    assert_eq!(approve["approved"], json!(true));
    let deny = burin_tui_render::decision_response(&request, "deny").expect("deny");
    assert_eq!(deny["approved"], json!(false));
    assert_eq!(deny["reason"], json!("Denied by user"));
}

// ---- overlay / picker key handling ------------------------------------

#[test]
fn approval_summary_does_not_panic_on_multibyte_truncation() {
    // A long raw-input JSON whose 79th byte splits a multibyte codepoint
    // used to panic (`&compact[..79]`), crashing the approval turn. The
    // char-based truncation must produce a clean, non-empty summary.
    let long_path = "/projects/".to_string() + &"日本語".repeat(40);
    let input = serde_json::json!({ "deeply": { "nested": long_path } });
    let summary = approval_summary("edit", Some(&input));
    // The tool is named on the overlay's header line, so the summary is only
    // the thing being decided and must not repeat it (bc#8708).
    assert!(
        !summary.starts_with("edit "),
        "the summary must not re-name the tool, got {summary:?}"
    );
    assert!(!summary.is_empty());
    assert!(summary.ends_with('…'), "long input should be elided");
}

// ---- spend limit + circuit breaker (burin#1480) -----------------------

#[test]
fn budget_exhausted_parks_the_blocking_stop_card() {
    let mut app = App::new();
    app.active_prompt_id = Some(9);
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    });
    app.runtime.set_status(AgentStatus::Running);

    apply_render_event(
        &mut app,
        &agent_event(
            "budget_exhausted",
            json!({ "maxIterations": 0, "budgetKind": "llm_cost_usd", "costUsd": 1.05 }),
        ),
    );

    let card = app.approval.as_ref().expect("stop card parked");
    assert_eq!(card.request.request_id, STOP_CARD_REQUEST_ID);
    assert_eq!(card.request.tool_name, "Spend limit reached");
    assert!(
        card.request.action_summary.contains("$1.05"),
        "final spend shown"
    );
    // The card halts the turn (awaiting the user's choice) and carries no
    // wire id (it is client-originated, not a harn waitpoint).
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
    assert_eq!(card.wire_id, Value::Null);
    assert!(app.modal_active());
}

// ---- session-scoped approval allowlist (burin#1460) -------------------

/// Every notice the transcript kept, in order. The trust answer's durable
/// record lives here; the status bar is read separately with `notice_text`.
fn timeline_notices(app: &App) -> Vec<String> {
    app.timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice.text.clone()),
            _ => None,
        })
        .collect()
}

/// Answering the session-open trust card writes the exact-path grant through
/// the same owning API `/trust` uses, and the notice reports the policy that
/// results rather than the fact that a file was written.
#[test]
fn trust_card_grant_records_the_workspace_and_lifts_the_read_only_guard() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());
    assert!(
        burin_tui_permissions::workspace_is_untrusted_read_only(&root),
        "the folder must start untrusted or the grant proves nothing"
    );

    let card = burin_tui_render::workspace_trust_request(&root);
    park_approval(&mut app, card, Value::Null);
    // Index 0 is "Trust this folder"; the card ships defaulted to index 1, so
    // this is the deliberate selection a user makes with Ctrl+Y or an arrow.
    app.approval.as_mut().unwrap().state = ApprovalState::with_selected(0);

    confirm_modal(&mut app, &transport).expect("confirm trust");

    assert!(app.approval.is_none(), "the card clears");
    assert!(
        !burin_tui_permissions::workspace_is_untrusted_read_only(&root),
        "granting must change the decision the agent runs under, not just the ledger"
    );
    assert!(ledger.exists(), "the exact-path entry is recorded");
    // One answer, said once. The founder report on 2026-09-01 was this
    // sentence printed twice on one screen — transcript and sticky notice —
    // so the status bar gets a short confirmation that is not the same line.
    let recorded = timeline_notices(&app);
    assert_eq!(
        recorded.len(),
        1,
        "one transcript line for one answer: {recorded:?}"
    );
    assert!(recorded[0].contains("is trusted"), "{}", recorded[0]);
    let status = app.notice_text().expect("outcome status line");
    assert_ne!(
        status, recorded[0],
        "the status bar must not repeat the transcript sentence"
    );
}

/// The engine starts limited in a folder that is not trusted, so an answer that
/// changes trust starts it again. A running turn is stopped only when trust is
/// taken away.
#[test]
fn a_changed_trust_answer_starts_the_engine_again() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    env.set("BURIN_TESTING", "1");
    env.set(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    let root = dir.path().to_string_lossy().into_owned();
    let answer = |action: &str| {
        let args = burin_tui_permissions::ActionArgs {
            action: Some(action.to_string()),
            ..Default::default()
        };
        burin_tui_permissions::run_trust(&root, &args).unwrap();
    };
    let restarts = |was_trusted: bool, turn_active: bool| {
        let mut app = App::new_with_project_root(root.clone());
        app.session_id = Some("session".to_string());
        if turn_active {
            app.active_prompt_id = Some(1);
        }
        app.follow_workspace_trust(was_trusted);
        app.restart_harn_requested
    };
    answer("grant");
    assert!(restarts(false, false), "granted between turns");
    assert!(!restarts(false, true), "granted during a turn");
    let mut app = App::new_with_project_root(root.clone());
    app.session_id = Some("session".to_string());
    app.active_prompt_id = Some(1);
    app.follow_workspace_trust(false);
    app.offer_folder_consent();
    assert!(!app.restart_harn_requested, "the turn carries on");
    app.active_prompt_id = None;
    app.offer_folder_consent();
    assert!(app.restart_harn_requested, "reconnects once the turn ends");
    app.restart_harn_requested = false;
    app.offer_folder_consent();
    assert!(!app.restart_harn_requested, "and only once");
    assert!(!restarts(true, false), "nothing changed");
    answer("revoke");
    assert!(restarts(true, true), "taken away during a turn");
    assert!(!restarts(false, false), "read-only stays read-only");
}

/// Another window can take trust away while a reply runs here. The reply ends
/// through the same stop as `/trust revoke`, and the person is told once.
#[test]
fn a_reply_stops_when_another_window_takes_trust_away() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", &ledger);
    let root = dir.path().to_string_lossy().into_owned();
    use burin_tui_util::workspace_trust::{record_workspace_trust_at, TrustDecision};
    let now = "2027-01-01T00:00:00Z";
    record_workspace_trust_at(&ledger, &root, TrustDecision::Trust, now).unwrap();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.clone());
    app.session_id = Some("session".to_string());
    app.active_prompt_id = Some(1);
    app.runtime.set_status(AgentStatus::Running);

    assert!(!app.check_workspace_trust(&transport));
    assert!(
        requests.try_recv().is_err(),
        "a trusted folder stops nothing"
    );
    record_workspace_trust_at(&ledger, &root, TrustDecision::Forget, now).unwrap();
    assert!(app.check_workspace_trust(&transport));

    let sent = requests.try_recv().expect("the reply is cancelled");
    assert!(format!("{sent:?}").contains("session/cancel"), "{sent:?}");
    assert!(!app.turn_in_flight());
    assert!(app.restart_harn_requested);
    app.tell_reply_stopped_for_lost_trust();
    app.tell_reply_stopped_for_lost_trust();
    assert!(!app.check_workspace_trust(&transport));
    let why = "Burin stopped this reply because the folder is no longer trusted.";
    assert_eq!(app.notice_text(), Some(why));
    let told = timeline_notices(&app);
    assert_eq!(told.iter().filter(|row| *row == why).count(), 1, "{told:?}");
}

/// An explicit read-only answer is recorded, as the IDE records it, so the
/// shared first-run card does not ask again next session. Esc records nothing.
#[test]
fn trust_card_decline_records_the_read_only_answer() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());

    let card = burin_tui_render::workspace_trust_request(&root);
    park_approval(&mut app, card, Value::Null);
    app.approval.as_mut().unwrap().state = ApprovalState::with_selected(1);

    confirm_modal(&mut app, &transport).expect("confirm read-only");

    assert!(app.approval.is_none());
    let written = std::fs::read_to_string(&ledger).expect("declining writes the ledger");
    assert!(written.contains("\"untrusted\""), "{written}");
    assert!(
        !burin_tui_permissions::workspace_trust_pending(&root),
        "a recorded answer is not asked again"
    );
    assert!(
        burin_tui_permissions::workspace_is_untrusted_read_only(&root),
        "the workspace stays read-only"
    );
    let recorded = timeline_notices(&app);
    assert_eq!(
        recorded.len(),
        1,
        "one transcript line for one answer: {recorded:?}"
    );
    assert!(recorded[0].contains("is read-only"), "{}", recorded[0]);
    let status = app.notice_text().expect("outcome status line");
    assert_ne!(
        status, recorded[0],
        "the status bar must not repeat the transcript sentence"
    );
    assert!(
        status.contains("Run /trust"),
        "the standing read-only line must still name the way back: {status}"
    );
}

/// Esc is the read-only answer, not a dropped decision. The card has no wire
/// waitpoint, so dismissing it must not try to answer one.
#[test]
fn trust_card_esc_is_the_read_only_answer() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());
    let card = burin_tui_render::workspace_trust_request(&root);
    park_approval(&mut app, card, Value::Null);

    dismiss_modal(&mut app, &transport).expect("dismiss trust card");

    assert!(app.approval.is_none());
    assert!(!ledger.exists(), "Esc records nothing");
    assert!(burin_tui_permissions::workspace_is_untrusted_read_only(
        &root
    ));
}

/// codex-backlog blocker 4: the untrusted-workspace predicate must read the
/// builtin trust overlay, not scan the merged effective document for a rule id.
/// Rule ids in the user layer are author-controlled, so a rule that merely
/// borrows the builtin id would otherwise make a trusted workspace report
/// read-only — and send its owner to /trust for a folder already trusted.
#[test]
fn a_user_rule_borrowing_the_builtin_id_does_not_fake_an_untrusted_workspace() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let user_policy = dir.path().join("user-permission-policy.json");
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_WORKSPACE_TRUST_PATH",
        "BURIN_PERMISSION_POLICY_USER_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);

    let root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::run_trust(&root, &burin_tui_permissions::ActionArgs::default())
        .expect("trust the workspace");
    // Control: trusting really did clear it, so the assertion below is about
    // the borrowed id and not about a workspace that was never trusted.
    assert!(!burin_tui_permissions::workspace_is_untrusted_read_only(
        &root
    ));

    std::fs::write(
        &user_policy,
        serde_json::to_string(&json!({
            "rules": [{
                "id": "workspace-untrusted-read-only",
                "action": "deny",
                "match": { "tool": "write" },
                "reason": "a user rule that merely borrows the builtin id"
            }]
        }))
        .unwrap(),
    )
    .unwrap();

    assert!(
        !burin_tui_permissions::workspace_is_untrusted_read_only(&root),
        "a trusted workspace must stay trusted no matter what ids user rules carry"
    );
}

/// An approval decision that nothing else records must land on the timeline
/// as a *classified* row.
///
/// The invariant this case has always defended is that authorisation stays
/// visible at every density. A transcript that shows a tool ran, with no
/// visible sign anyone agreed, implies it ran unasked. An uncoded
/// confirmation is merely informational and is folded away at `minimal`,
/// which is exactly that failure. It also has to break a tool-call group
/// structurally, so a run of reads spanning an approval is never summed into
/// one count.
///
/// NARROWED for bc#8751, and the reason is worth reading rather than
/// inferring from a diff. The invariant did not weaken; it moved to a better
/// owner. A granted call now carries its own authorisation on the result row
/// (`\u{b7} you approved this`), at every density, so the separate scrollback
/// row is a duplicate and a plain grant is only a status-line flash. That
/// case is proved in `approval_notices.rs`, where the marker is asserted
/// through the rendered transcript at `Minimal`, `Standard` and `Full`.
///
/// What is left here is the case with no row to carry the fact: a denial.
/// The work did not happen, so there is no result row, and nothing else in
/// the transcript would record that the decision was made.
#[test]
fn an_approval_decision_nothing_else_records_lands_as_a_classified_row() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_a", "write", "write a.rs"),
        json!(1),
    );
    let deny = app
        .approval
        .as_ref()
        .expect("parked")
        .request
        .options
        .iter()
        .position(|option| option.id.contains("deny") || option.id.contains("reject"))
        .expect("a deny option is offered");
    app.approval.as_mut().unwrap().state = ApprovalState::with_selected(deny);

    confirm_modal(&mut app, &transport).expect("decide the approval");
    let _reply = req_rx.try_recv().expect("the decision reaches the wire");

    let coded: Vec<&burin_tui_state::Notice> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice),
            _ => None,
        })
        .filter(|notice| notice.code.as_deref() == Some(burin_tui_state::BURIN_APPROVAL_CODE))
        .collect();
    assert_eq!(
        coded.len(),
        1,
        "one approval decision, one coded row; found {:?}",
        app.timeline
            .iter()
            .filter_map(|item| match &item.kind {
                burin_tui_state::TimelineKind::Notice(notice) => Some(notice.text.clone()),
                _ => None,
            })
            .collect::<Vec<_>>()
    );
    assert_eq!(
        burin_tui_state::classify(coded[0]),
        burin_tui_state::NoticeClass::Actionable,
        "an approval decision is never folded away"
    );
    for density in burin_tui_state::TranscriptDensity::ALL {
        assert!(
            burin_tui_state::notice_visible_at(coded[0], density),
            "the decision must be readable at {density:?}"
        );
    }
}
