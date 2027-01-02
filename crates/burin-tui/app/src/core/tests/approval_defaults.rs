//! Approval-modal defaults: what a fresh session does without asking, what it
//! must still ask about, and what "remember" changes.
//!
//! Split out of `misc.rs`, which crossed the 1500-line new-file cap. These six
//! tests are the behavioural contract this PR changes — auto-edit as the
//! interactive default, and no tier that leans on default-allow — so they get a
//! file named after the invariant rather than sitting in a grab bag.

use super::super::actions::confirm_modal;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_render::ApprovalRequest;
use burin_tui_state::AgentStatus;
use serde_json::json;

#[test]
fn plain_approve_does_not_remember() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(3);
    // First option = plain Approve.
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_x", "read", "read a.rs"),
        json!(9),
    );
    confirm_modal(&mut app, &transport).expect("confirm approve");
    assert!(!app.is_tool_session_allowed("read"));
}

#[test]
fn remembered_tool_auto_approves_without_modal() {
    // With `read` on the session allowlist, a fresh `session/request_permission`
    // for `read` replies on the wire and never parks a modal.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(3);
    app.session_allowed_tools.insert("read".to_string());
    let responder = burin_tui_engine::LocalHostResponder;

    let frame = json!({
        "jsonrpc": "2.0",
        "id": 55,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_55", "t55", "read", json!({ "path": "a.rs" }))
    })
    .to_string();

    let mut rendered = 0usize;
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true, // interactive
        &frame,
        &mut |_app: &App| {
            rendered += 1;
            Ok(())
        },
    )
    .expect("handle frame");

    // No modal parked, runtime not flipped to awaiting-approval, and a wire
    // reply was sent echoing the same request id.
    assert!(app.approval.is_none(), "auto-approved: no modal");
    assert_ne!(app.runtime.status(), AgentStatus::AwaitingApproval);
    assert_eq!(rendered, 0, "auto-approve does not re-render");
    let reply = req_rx.try_recv().expect("a wire reply was sent");
    assert_eq!(reply["id"], json!(55), "reply echoes the request id");
    assert_eq!(
        reply["result"]["outcome"]["outcome"],
        json!("selected"),
        "canonical selected grant"
    );
}

#[test]
fn prompt_writes_mode_auto_approves_reads_and_prompts_writes() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        dir.path().join("user-permission-policy.json"),
    );
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.active_prompt_id = Some(3);
    app.set_approval_rung(
        burin_tui_permissions::permission_policy::approval_rung("prompt-writes")
            .expect("prompt-writes is on the ladder"),
    );
    let responder = burin_tui_engine::LocalHostResponder;

    let read_frame = json!({
        "jsonrpc": "2.0",
        "id": 57,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_57", "t57", "read", json!({ "path": "a.rs" }))
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &read_frame,
        &mut |_| Ok(()),
    )
    .expect("read frame");

    assert!(app.approval.is_none(), "read-like request should continue");
    let read_reply = req_rx.try_recv().expect("read reply");
    assert_eq!(read_reply["id"], json!(57));
    assert_eq!(
        read_reply["result"]["outcome"]["outcome"],
        json!("selected")
    );

    let edit_frame = json!({
        "jsonrpc": "2.0",
        "id": 58,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_58", "t58", "edit", json!({ "path": "a.rs" }))
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &edit_frame,
        &mut |_| Ok(()),
    )
    .expect("edit frame");

    assert_eq!(
        app.approval
            .as_ref()
            .expect("write-like request should prompt")
            .wire_id,
        json!(58)
    );
    assert!(
        req_rx.try_recv().is_err(),
        "prompted request waits for a choice"
    );
}

/// The product claim, on the canonical interactive path: a fresh session in a
/// trusted workspace with no policy on disk edits without parking a modal, and
/// still parks one for a command.
///
/// The mode is NOT set here — that is the point. The host-resolved constructor
/// must already be in the default tier.
///
/// Falsifier: set `DEFAULT_INTERACTIVE_APPROVAL_MODE` back to
/// `ApprovalMode::Prompt` and the edit parks a modal instead of continuing.
#[test]
fn a_fresh_session_edits_without_asking_and_still_asks_before_a_command() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        dir.path().join("user-permission-policy.json"),
    );
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    // Trust the folder through the owning API rather than by hand-writing the
    // ledger, so a schema change breaks this loudly instead of silently
    // leaving the workspace untrusted (which would make the edit park a modal
    // for the wrong reason and read as a pass of the wrong claim).
    burin_tui_permissions::permission_policy::record_workspace_trust(
        &dir.path().to_string_lossy(),
        burin_tui_permissions::permission_policy::TrustDecision::Trust,
        "2026-08-30T00:00:00Z",
    )
    .expect("trust the workspace");

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_host_config(
        dir.path().to_string_lossy().into_owned(),
        AppHostConfig::resolve_from_host(),
    );
    app.active_prompt_id = Some(3);
    let responder = burin_tui_engine::LocalHostResponder;

    // Carry the side effect the way Harn does, under
    // `toolCall._meta.harn.policyDecision.context` — the tier's semantic rule
    // matches on it, so a frame without it would exercise the undeclared path
    // instead of the one this test is about.
    let annotated = |request_id: &str, call_id: &str, tool: &str, args, side_effect: &str| {
        let mut params = permission_params(request_id, call_id, tool, args);
        params["toolCall"]["_meta"] = json!({
            "harn": { "policyDecision": { "context": { "side_effect": side_effect } } }
        });
        params
    };

    let edit_frame = json!({
        "jsonrpc": "2.0",
        "id": 71,
        "method": "session/request_permission",
        "params": annotated(
            "hitl_approval_s1_71",
            "t71",
            "edit",
            json!({ "path": "a.rs" }),
            "workspace_write"
        )
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &edit_frame,
        &mut |_| Ok(()),
    )
    .expect("edit frame");

    assert!(
        app.approval.is_none(),
        "an edit in a trusted workspace must not park a modal under the default"
    );
    let edit_reply = req_rx.try_recv().expect("edit reply");
    assert_eq!(edit_reply["id"], json!(71));
    assert_eq!(
        edit_reply["result"]["outcome"]["outcome"],
        json!("selected")
    );

    let run_frame = json!({
        "jsonrpc": "2.0",
        "id": 72,
        "method": "session/request_permission",
        "params": annotated(
            "hitl_approval_s1_72",
            "t72",
            "run",
            json!({ "command": "ls" }),
            "process_exec"
        )
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &run_frame,
        &mut |_| Ok(()),
    )
    .expect("run frame");

    assert_eq!(
        app.approval
            .as_ref()
            .expect("a command must still park a modal under the default")
            .wire_id,
        json!(72)
    );
    assert!(
        req_rx.try_recv().is_err(),
        "prompted request waits for a choice"
    );
}

/// The allow-by-omission class, on the canonical interactive path: an MCP tool
/// arrives with no `_meta.harn.policyDecision` at all, so it declares no side
/// effect and no rule names it.
///
/// Falsifier: drop `mode-auto-edit-undeclared-side-effect` from the mode layer
/// and this request is auto-approved instead of parking a modal.
#[test]
fn an_mcp_shaped_tool_with_no_declared_side_effect_parks_a_modal() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        dir.path().join("user-permission-policy.json"),
    );
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    burin_tui_permissions::permission_policy::record_workspace_trust(
        &dir.path().to_string_lossy(),
        burin_tui_permissions::permission_policy::TrustDecision::Trust,
        "2026-08-30T00:00:00Z",
    )
    .expect("trust the workspace");

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.active_prompt_id = Some(3);
    let responder = burin_tui_engine::LocalHostResponder;

    let frame = json!({
        "jsonrpc": "2.0",
        "id": 73,
        "method": "session/request_permission",
        "params": permission_params(
            "hitl_approval_s1_73",
            "t73",
            "acme_server__place_order",
            json!({ "sku": "x" })
        )
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("mcp frame");

    assert_eq!(
        app.approval
            .as_ref()
            .expect("an undeclared tool must park a modal, not run")
            .request
            .tool_name,
        "acme_server__place_order"
    );
    assert!(
        req_rx.try_recv().is_err(),
        "prompted request waits for a choice"
    );
}

#[test]
fn unremembered_tool_still_parks_modal() {
    // The park-vs-auto-approve decision consults the permission policy, which
    // resolves `BURIN_PERMISSION_POLICY_USER_PATH` / `BURIN_WORKSPACE_TRUST_PATH`
    // from the *process-global* env. Without isolating those, a concurrently
    // running test that pins them to a temp policy remembering `run` leaks in
    // and auto-approves here, leaving `app.approval` empty (flaky CI failure).
    // Hold the shared env lock and pin the vars to an isolated, empty temp tree
    // so no policy is read and the default prompt/park path is exercised.
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        dir.path().join("user-permission-policy.json"),
    );
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(3);
    // `run` is NOT remembered; `read` is.
    app.session_allowed_tools.insert("read".to_string());
    let responder = burin_tui_engine::LocalHostResponder;
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 56,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_56", "t56", "run", json!({ "command": "ls" }))
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("handle frame");
    let pending = app
        .approval
        .as_ref()
        .expect("modal parked for un-remembered tool");
    assert_eq!(pending.request.tool_name, "run");
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
}

/// A question for the person is asked although approvals run on Auto and the
/// tool was allowed for the session, and it offers nothing to remember.
#[test]
fn a_question_for_the_person_is_asked_despite_auto_and_a_remembered_yes() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let _env = EnvGuard::new(&[
        "BURIN_TESTING",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
    ]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        dir.path().join("user-permission-policy.json"),
    );
    std::env::set_var(
        "BURIN_WORKSPACE_TRUST_PATH",
        dir.path().join("workspace-trust.json"),
    );
    let root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::permission_policy::record_workspace_trust(
        &root,
        burin_tui_permissions::permission_policy::TrustDecision::Trust,
        "2026-08-30T00:00:00Z",
    )
    .expect("trust the made-up project");
    let authorities = [
        (json!({"authority": "mode", "mode": "ask"}), true),
        (json!({"authority": "made_up_later"}), true),
        (json!({}), false),
    ];
    for remembered in [true, false] {
        for (metadata, asks) in &authorities {
            let (transport, _req_rx) = ChannelTransport::for_test();
            let mut app = App::new_with_project_root(&root);
            app.active_prompt_id = Some(3);
            app.set_approval_rung(
                burin_tui_permissions::permission_policy::approval_rung("auto").unwrap(),
            );
            if remembered {
                app.session_allowed_tools.insert("notes__post".to_string());
            }
            let input = json!({"text": "message ".repeat(24), "targets": ["team"]});
            let mut params = permission_params("r", "t", "notes__post", input.clone());
            params["toolCall"]["_meta"] = json!({"harn": {"policyDecision": {
                "reason": "made-up rule", "required_approval": {"metadata": metadata}
            }}});
            let frame = json!({
                "jsonrpc": "2.0", "id": 57, "method": "session/request_permission", "params": params
            });
            let responder = burin_tui_engine::LocalHostResponder;
            handle_frame(
                &mut app,
                &transport,
                &responder,
                true,
                &frame.to_string(),
                &mut |_| Ok(()),
            )
            .expect("handle frame");
            assert_eq!(
                app.approval.is_some(),
                *asks,
                "{metadata} remembered={remembered}"
            );
            let Some(card) = &app.approval else {
                continue;
            };
            assert!(card.request.options.iter().all(|option| !option.remember));
            let detail = card.request.detail.as_deref().expect("the full call");
            assert_eq!(serde_json::from_str::<Value>(detail).unwrap(), input);
            assert_eq!(
                burin_tui_state::humanize(&card.request.tool_name),
                "Notes post",
                "the card's heading names the server and the tool"
            );
            let said = card
                .request
                .risk_reason
                .as_deref()
                .expect("the card says why it asks");
            if metadata["mode"] == "ask" {
                assert_eq!(
                    said,
                    "Ask mode asks before every call to a connected server."
                );
            }
            confirm_modal(&mut app, &transport).expect("answer the card");
            assert_eq!(
                app.is_tool_session_allowed("notes__post"),
                remembered,
                "an answer changes nothing that was remembered"
            );
        }
    }
}
