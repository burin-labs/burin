//! How `PermissionPolicy` answers a `session/request_permission`, asserted
//! through the real responder rather than by calling `decide` directly.
//!
//! Lives beside the other host test modules so `tests.rs` stays the shared
//! harness rather than a catch-all.

use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// A refusal reports as a rejection, not as an abandoned request (bc#6524).
///
/// `cancelled` is what a request that went away looks like, and it invites a
/// retry. A host that decided not to permit the call has to say the other
/// thing, or the agent reads a denial as a transient failure.
#[test]
fn permission_policy_deny_all_selects_the_rejection_option() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        permission_policy: PermissionPolicy::DenyAll("review mode".to_string()),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    let decision = ok(r.respond(
        burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
        &permission_params("write", json!({})),
    ));
    assert_eq!(
        decision,
        json!({
            "outcome": { "outcome": "selected", "optionId": "reject-token" },
            "reason": "review mode"
        })
    );
}

/// With nobody there, a question for the person is refused and the agent reads
/// why, whatever the run approves by itself.
#[test]
fn a_question_for_the_person_is_refused_with_its_reason_when_nobody_is_there() {
    let mut params = permission_params("notes__post", json!({}));
    params["toolCall"]["_meta"] = json!({"harn": {"policyDecision": {
        "reason": "Ask mode asks before every call to a connected server.",
        "required_approval": {"metadata": {"authority": "mode", "mode": "ask"}}
    }}});
    for policy in [
        PermissionPolicy::AutoApprove,
        PermissionPolicy::DenyAll("no approval here".to_string()),
    ] {
        let dir = TempDir::new().unwrap();
        let config = HostConfig {
            permission_policy: policy,
            ..Default::default()
        };
        let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
        let decision = ok(r.respond(
            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
            &params,
        ));
        assert_eq!(
            decision,
            json!({
                "outcome": { "outcome": "selected", "optionId": "reject-token" },
                "reason": "Ask mode asks before every call to a connected server. \
                           Nobody is here to answer, so the call was refused."
            })
        );
    }
}

/// Only when the request offers no way to say no.
#[test]
fn permission_policy_deny_all_falls_back_to_cancelled_without_a_reject_option() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        permission_policy: PermissionPolicy::DenyAll("review mode".to_string()),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    let mut params = permission_params("write", json!({}));
    params["options"] = json!([
        { "optionId": "grant-once-token", "name": "Allow", "kind": "allow_once" }
    ]);
    let decision = ok(r.respond(
        burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
        &params,
    ));
    assert_eq!(decision, json!({ "outcome": { "outcome": "cancelled" } }));
}

#[test]
fn permission_policy_auto_approves_with_nested_selected_outcome() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let decision = ok(r.respond(
        burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
        &permission_params("read", json!({})),
    ));
    assert_eq!(
        decision,
        json!({ "outcome": { "outcome": "selected", "optionId": "grant-once-token" } })
    );
}

#[test]
fn malformed_permission_request_cannot_reach_needs_ui_or_custom_policy() {
    let dir = TempDir::new().unwrap();
    let malformed = json!({
        "requestId": "request-unsafe",
        "toolCall": { "toolCallId": "call-unsafe" }
    });

    let needs_ui = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            permission_policy: PermissionPolicy::NeedsUi(json!({
                "outcome": { "outcome": "selected", "optionId": "blank-modal-grant" }
            })),
            ..Default::default()
        },
    );
    assert_eq!(
        ok(needs_ui.respond(
            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
            &malformed,
        )),
        burin_tui_protocol::permission_cancelled_outcome(),
        "invalid ACP must fail closed before the UI policy is consulted",
    );

    let called = Arc::new(AtomicBool::new(false));
    let called_by_policy = Arc::clone(&called);
    let custom = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            permission_policy: PermissionPolicy::Custom(Arc::new(move |_, _| {
                called_by_policy.store(true, Ordering::SeqCst);
                json!({
                    "outcome": { "outcome": "selected", "optionId": "custom-grant" }
                })
            })),
            ..Default::default()
        },
    );
    assert_eq!(
        ok(custom.respond(
            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
            &malformed,
        )),
        burin_tui_protocol::permission_cancelled_outcome(),
        "invalid ACP must fail closed before a custom policy is consulted",
    );
    assert!(!called.load(Ordering::SeqCst));
}
