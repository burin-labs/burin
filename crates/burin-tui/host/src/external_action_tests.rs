//! Host-boundary tests for consequential external actions and their receipts.

use super::tests::host_call;
use super::*;
use tempfile::TempDir;

fn activity_json() -> serde_json::Value {
    json!({
        "schema": "harn.external_action_activity.v1",
        "kind": "external_action",
        "id": "activity_host_1",
        "action_id": "action_host_1",
        "intent_fingerprint": "sha256:host",
        "provider": "google",
        "capability": "calendar.events.write",
        "operation": "events.create",
        "environment": "test",
        "summary": "Create trip calendar event",
        "status": "confirmed",
        "updated_at_ms": 42,
        "requester": {"actor": {"kind": "user", "id": "fixture-user"}},
        "policy_evaluations": [
            {"layer": "user_policy", "outcome": "allowed", "reason_code": "manual_approval"}
        ],
        "decision": {
            "outcome": "approved", "decider": "person", "decided_at_ms": 40,
            "reason_code": "manual_approval", "actor": {"kind": "user", "id": "fixture-user"}
        },
        "dispatch": {"attempted": true, "adapter_id": "google-fixture"},
        "reconciliation": {"attempted": false, "status": "not_needed"},
        "receipt": {
            "schema": "harn.external_action_receipt.v1",
            "id": "receipt_host_1",
            "action_id": "action_host_1",
            "intent_fingerprint": "sha256:host",
            "idempotency_key": "idem_host_1",
            "provider": "google",
            "capability": "calendar.events.write",
            "operation": "events.create",
            "environment": "test",
            "adapter_id": "google-fixture",
            "outcome": "confirmed",
            "status": "confirmed",
            "next_action": "none",
            "dispatch_attempted": true,
            "recorded_at_ms": 42,
            "evidence_refs": ["google:event_1"]
        }
    })
}

#[test]
fn external_action_policy_is_separate_from_generic_auto_approve() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        permission_policy: PermissionPolicy::AutoApprove,
        external_action_policy: burin_tui_external_actions::UserPolicy::default(),
        external_action_ledger_path: Some(dir.path().join("actions.sqlite")),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path(), config);
    let decision = host_call(
        &r,
        "external_action.authorize",
        json!({
            "intentFingerprint": "sha256:abc",
            "provider": "duffel",
            "capability": "flights.book",
            "operation": "orders.create",
            "environment": "test",
            "externalSpend": {"currency": "USD", "amount_minor": 50000},
            "adversarialReviewPassed": true,
            "authenticationAssurance": "session"
        }),
    );
    assert_eq!(decision["outcome"], "approval_required");
    assert_eq!(decision["reasonCode"], "approval_required");
}

#[test]
fn external_action_receipts_round_trip_through_global_ledger() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        external_action_ledger_path: Some(dir.path().join("actions.sqlite")),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path(), config);
    host_call(
        &r,
        "external_action.record",
        json!({"activity": activity_json()}),
    );
    let list = host_call(&r, "external_action.list", json!({"limit": 10}));
    assert_eq!(list["entries"][0]["receipt"]["id"], "receipt_host_1");
    assert_eq!(list["entries"][0]["provider"], "google");
}

#[test]
fn external_action_receipt_boundary_rejects_malformed_fields() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        external_action_ledger_path: Some(dir.path().join("actions.sqlite")),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path(), config);
    let response = responder.respond(
        "host/call",
        &json!({
            "name": "external_action.record",
            "args": {"activity": {"schema": "harn.external_action_activity.v1", "unexpected": true}}
        }),
    );
    match response {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            assert!(message.contains("external_action.record rejected its input"));
        }
        HostResponse::Ok(value) => panic!("malformed receipt was accepted: {value}"),
    }
}
