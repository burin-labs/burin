//! Session approval must evaluate construction-owned policy files, not the
//! live process environment (bc#7913). Split out of `approvals.rs` so that
//! file stays under the 1500-line new-file cap.

use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::AgentStatus;
use serde_json::json;

/// A sibling `/permissions` writer holding the env lock could point
/// `BURIN_PERMISSION_POLICY_USER_PATH` at a temp document (or a half-written
/// one). Fail-closed deny-all then auto-answered the request, so the unguarded
/// victim saw no modal.
///
/// `App::new()` now evaluates the construction-time isolated path. The live
/// document is the positive control: the same frame without an `App` snapshot
/// would not park.
#[test]
fn interactive_permission_ignores_live_user_policy_that_fails_closed() {
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let user_policy = dir.path().join("user-permission-policy.json");
    let trust = dir.path().join("workspace-trust.json");
    std::fs::write(&user_policy, b"{").expect("malformed live policy");
    let _env = burin_tui_util::test_env::permission_policy(&user_policy, &trust);

    let live = burin_tui_permissions::build_effective_policy_without_path_approval_memory(
        ".",
        burin_tui_permissions::permission_policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
        None,
    );
    assert!(
        live.rules
            .iter()
            .any(|rule| rule.id == "invalid-user-permission-policy"),
        "instrument: live env must fail closed so this would have skipped the modal"
    );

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
    assert!(
        app.approval.is_some(),
        "construction-owned policy path must still park the modal"
    );
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
}
