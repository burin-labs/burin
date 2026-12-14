use super::*;
use burin_tui_protocol::{HarnActivityKind, HarnExternalActionActivityStatus};
use serde_json::json;

#[derive(Deserialize)]
struct PolicyCases {
    schema: String,
    cases: Vec<PolicyCase>,
}

#[derive(Deserialize)]
struct PolicyCase {
    id: String,
    user: UserPolicy,
    managed: Option<ManagedPolicy>,
    request: ActionRequest,
    expected: ExpectedDecision,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExpectedDecision {
    outcome: PolicyOutcome,
    reason_code: String,
}

fn request(environment: &str, amount_minor: i64) -> ActionRequest {
    ActionRequest {
        intent_fingerprint: "sha256:abc".into(),
        provider: "duffel".into(),
        capability: "flights.book".into(),
        operation: "orders.create".into(),
        environment: environment.into(),
        external_spend: Some(Money {
            currency: "USD".into(),
            amount_minor,
        }),
        adversarial_review_passed: true,
        authentication_assurance: "session".into(),
    }
}

fn activity_request(id: &str, fingerprint: &str, outcome: &str, status: &str) -> RecordRequest {
    let dispatched = matches!(outcome, "confirmed" | "rejected" | "indeterminate");
    serde_json::from_value(json!({
        "activity": {
            "schema": "harn.external_action_activity.v1",
            "kind": "external_action",
            "id": format!("activity_{id}"),
            "action_id": format!("action_{id}"),
            "intent_fingerprint": fingerprint,
            "provider": "duffel",
            "capability": "flights.book",
            "operation": "orders.create",
            "environment": "test",
            "summary": "Test flight",
            "external_spend": {"currency": "USD", "amount_minor": 12345},
            "status": status,
            "updated_at_ms": 1000,
            "requester": {"actor": {"kind": "user", "id": "fixture-user"}},
            "policy_evaluations": [
                {"layer": "user_policy", "outcome": "allowed", "reason_code": "manual_approval"}
            ],
            "decision": {
                "outcome": "approved", "decider": "person", "decided_at_ms": 900,
                "reason_code": "manual_approval", "actor": {"kind": "user", "id": "fixture-user"}
            },
            "authorization": {
                "method": "manual", "authentication_assurance": "session",
                "issued_at_ms": 900, "expires_at_ms": 1200
            },
            "dispatch": {"attempted": dispatched, "adapter_id": "duffel-fixture"},
            "reconciliation": {"attempted": false, "status": "not_needed"},
            "receipt": {
                "schema": "harn.external_action_receipt.v1",
                "id": id,
                "action_id": format!("action_{id}"),
                "intent_fingerprint": fingerprint,
                "idempotency_key": format!("idem_{id}"),
                "provider": "duffel",
                "capability": "flights.book",
                "operation": "orders.create",
                "environment": "test",
                "adapter_id": "duffel-fixture",
                "outcome": outcome,
                "status": status,
                "next_action": "none",
                "dispatch_attempted": dispatched,
                "recorded_at_ms": 1000,
                "provider_action_id": "ord_1",
                "evidence_refs": ["duffel:ord_1"]
            }
        }
    }))
    .expect("typed activity request")
}

fn external_action(entry: &ActivityEntry) -> &ActivityRecord {
    let ActivityEntry::ExternalAction(activity) = entry else {
        panic!("expected external-action activity")
    };
    activity
}

fn permission_activity(id: &str, request_id: &str) -> PermissionActivityRecord {
    serde_json::from_value(json!({
        "schema": "harn.tool_permission_activity.v1",
        "kind": "tool_permission",
        "id": id,
        "request_id": request_id,
        "tool_name": "write_file",
        "scope": {
            "tool_kind": "edit",
            "side_effect": "workspace_write",
            "capabilities": ["fs.write"]
        },
        "outcome": "approved",
        "decider": "person",
        "policy_evaluations": [{
            "layer": "user_policy",
            "outcome": "approval_required",
            "rule_id": "writes-ask",
            "risk_labels": ["workspace_write"]
        }],
        "grant": {"scope": "session", "expires": "session_end", "reusable": false},
        "requester": {
            "session_id": "session-1",
            "agent_id": "assistant",
            "model_provider": "openai",
            "model_id": "test-model"
        },
        "occurred_at_ms": 2000
    }))
    .expect("typed permission activity")
}

#[test]
fn defaults_require_approval_and_disable_live() {
    assert_eq!(
        evaluate(&UserPolicy::default(), None, &request("test", 50_00)).outcome,
        PolicyOutcome::ApprovalRequired
    );
    assert_eq!(
        evaluate(&UserPolicy::default(), None, &request("live", 50_00)).outcome,
        PolicyOutcome::Denied
    );
}

#[test]
fn managed_policy_can_only_tighten_auto_mode() {
    let user = UserPolicy {
        approval_mode: ApprovalMode::AdversarialAuto,
        ..UserPolicy::default()
    };
    assert_eq!(
        evaluate(&user, None, &request("test", 50_00)).outcome,
        PolicyOutcome::Authorized
    );
    let managed = ManagedPolicy {
        forbid_auto_approval: true,
        ..ManagedPolicy::default()
    };
    let decision = evaluate(&user, Some(&managed), &request("test", 50_00));
    assert_eq!(decision.outcome, PolicyOutcome::ApprovalRequired);
    assert_eq!(decision.policy_evaluations.len(), 2);
    assert_eq!(
        decision.policy_evaluations[0].layer,
        PolicyLayer::UserPolicy
    );
    assert_eq!(
        decision.policy_evaluations[0].outcome,
        PolicyEvaluationOutcome::Allowed
    );
    assert_eq!(
        decision.policy_evaluations[1].layer,
        PolicyLayer::ManagedPolicy
    );
    assert_eq!(
        decision.policy_evaluations[1].outcome,
        PolicyEvaluationOutcome::ApprovalRequired
    );
}

#[test]
fn auto_mode_never_bypasses_adversarial_review_or_limit() {
    let user = UserPolicy {
        approval_mode: ApprovalMode::AdversarialAuto,
        test_auto_limit_minor: 10_000,
        ..UserPolicy::default()
    };
    let mut unsafe_request = request("test", 50_00);
    unsafe_request.adversarial_review_passed = false;
    assert_eq!(
        evaluate(&user, None, &unsafe_request).outcome,
        PolicyOutcome::ApprovalRequired
    );
    assert_eq!(
        evaluate(&user, None, &request("test", 10_100)).outcome,
        PolicyOutcome::ApprovalRequired
    );
}

#[test]
fn ledger_is_idempotent_and_sums_only_confirmed_spend() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let request = activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed");
    let first = ledger.record(&request.activity).unwrap();
    let replay = ledger.record(&request.activity).unwrap();
    assert!(first.recorded);
    assert!(!replay.recorded);
    assert_eq!(ledger.list(10).unwrap().entries.len(), 1);
    assert_eq!(
        ledger.spend_summary(0).unwrap().totals[0].amount_minor,
        12345
    );
}

#[test]
fn ledger_requires_retry_lineage_to_match_the_receipt() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let retry = json!({
        "schema": "harn.external_action_retry_link.v1",
        "previous_action_id": "action-prior",
        "previous_receipt_id": "receipt-prior",
    });
    let mut value = serde_json::to_value(activity_request(
        "receipt_retry",
        "sha256:retry",
        "confirmed",
        "confirmed",
    ))
    .unwrap();
    value["activity"]["effect_fingerprint"] = json!("sha256:effect-retry");
    value["activity"]["retry"] = retry.clone();
    value["activity"]["receipt"]["effect_fingerprint"] = json!("sha256:effect-retry");
    value["activity"]["receipt"]["retry"] = retry;
    let accepted: RecordRequest = serde_json::from_value(value.clone()).unwrap();
    ledger.record(&accepted.activity).unwrap();
    let history = ledger.list(1).unwrap();
    let stored = external_action(&history.entries[0]);
    assert_eq!(
        stored.effect_fingerprint.as_deref(),
        Some("sha256:effect-retry")
    );
    assert_eq!(
        stored
            .receipt
            .as_ref()
            .and_then(|receipt| receipt.retry.as_ref())
            .map(|retry| retry.previous_receipt_id.as_str()),
        Some("receipt-prior")
    );

    value["activity"]["receipt"]["retry"]["previous_receipt_id"] = json!("receipt-other");
    let invalid: RecordRequest = serde_json::from_value(value).unwrap();
    assert_eq!(
        ledger.record(&invalid.activity).unwrap_err(),
        "receipt does not match its activity"
    );
}

#[test]
fn ledger_rejects_rewriting_immutable_facts_under_one_fingerprint() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let original = activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed");
    ledger.record(&original.activity).unwrap();

    let mut altered = original.activity;
    altered.updated_at_ms += 1;
    altered.requester.session_id = Some("different-session".to_string());
    assert_eq!(
        ledger.record(&altered).unwrap_err(),
        "activity update changes immutable intent or requester facts"
    );
}

#[test]
fn ledger_rejects_rewriting_a_terminal_outcome() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let confirmed = activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed");
    ledger.record(&confirmed.activity).unwrap();

    let mut denied = activity_request("receipt_1", "sha256:abc", "denied", "denied");
    denied.activity.updated_at_ms += 1;
    assert_eq!(
        ledger.record(&denied.activity).unwrap_err(),
        "terminal activity snapshot may only replay identically"
    );
    assert_eq!(
        external_action(&ledger.list(10).unwrap().entries[0]).status,
        HarnExternalActionActivityStatus::Confirmed
    );
}

#[test]
fn ledger_serializes_the_first_read_before_a_competing_insert() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("actions.sqlite");
    let ledger = Ledger::open(&path).unwrap();
    let concurrent = Ledger::open(&path).unwrap();
    let confirmed = activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed");
    let raw = serde_json::to_string(&confirmed.activity).unwrap();

    let blocker = rusqlite::Connection::open(&path).unwrap();
    blocker
        .busy_timeout(std::time::Duration::from_secs(5))
        .unwrap();
    blocker.execute_batch("BEGIN IMMEDIATE").unwrap();
    blocker
        .execute(
            "INSERT INTO activity_records
               (activity_id, kind, stable_key, status, occurred_at_ms, updated_at_ms,
                currency, amount_minor, activity_json)
             VALUES (?1, 'external_action', ?2, 'confirmed', ?3, ?3, 'USD', 75000, ?4)",
            rusqlite::params![
                confirmed.activity.id,
                confirmed.activity.intent_fingerprint,
                confirmed.activity.updated_at_ms,
                raw,
            ],
        )
        .unwrap();

    let mut proposal = confirmed.activity.clone();
    proposal.status = HarnExternalActionActivityStatus::ApprovalPending;
    proposal.updated_at_ms += 1;
    proposal.dispatch.attempted = false;
    proposal.dispatch.adapter_id = None;
    proposal.reconciliation = None;
    proposal.receipt = None;
    let (sent, received) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || sent.send(concurrent.record(&proposal)).unwrap());
    assert!(matches!(
        received.recv_timeout(std::time::Duration::from_millis(100)),
        Err(std::sync::mpsc::RecvTimeoutError::Timeout)
    ));

    blocker.execute_batch("COMMIT").unwrap();
    assert_eq!(
        received
            .recv_timeout(std::time::Duration::from_secs(5))
            .unwrap()
            .unwrap_err(),
        "terminal activity snapshot may only replay identically"
    );
    worker.join().unwrap();
    assert_eq!(
        external_action(&ledger.list(10).unwrap().entries[0]).status,
        HarnExternalActionActivityStatus::Confirmed
    );
}

#[test]
fn ledger_rejects_moving_activity_progress_backward() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let mut dispatch =
        activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed").activity;
    dispatch.status = HarnExternalActionActivityStatus::DispatchPending;
    dispatch.updated_at_ms = 1_000;
    dispatch.dispatch.attempted = false;
    dispatch.receipt = None;
    ledger.record(&dispatch).unwrap();

    let mut approval = dispatch;
    approval.status = HarnExternalActionActivityStatus::ApprovalPending;
    approval.updated_at_ms += 1;
    assert_eq!(
        ledger.record(&approval).unwrap_err(),
        "activity progress may not move backward"
    );
}

#[test]
fn v1_receipts_migrate_into_the_single_activity_table() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("actions.sqlite");
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE schema_version (version INTEGER NOT NULL);
         INSERT INTO schema_version(version) VALUES (1);
         CREATE TABLE external_action_receipts (
           receipt_id TEXT PRIMARY KEY, intent_fingerprint TEXT NOT NULL,
           provider TEXT NOT NULL, capability TEXT NOT NULL, operation TEXT NOT NULL,
           environment TEXT NOT NULL, outcome TEXT NOT NULL, status TEXT NOT NULL,
           recorded_at_ms INTEGER NOT NULL, provider_action_id TEXT,
           evidence_refs_json TEXT NOT NULL, currency TEXT, amount_minor INTEGER,
           display_summary TEXT NOT NULL
         );
         INSERT INTO external_action_receipts VALUES
           ('receipt_old','sha256:old','duffel','flights.book','orders.create','test',
            'confirmed','confirmed',7,'ord_old','[\"duffel:ord_old\"]','USD',12345,
            'Legacy test flight');",
        )
        .unwrap();
    drop(connection);

    let ledger = Ledger::open(&path).unwrap();
    let entries = ledger.list(10).unwrap().entries;
    assert_eq!(entries.len(), 1);
    let activity = external_action(&entries[0]);
    assert_eq!(activity.receipt.as_ref().unwrap().id, "receipt_old");
    assert_eq!(activity.requester.actor.kind, "legacy");
    assert_eq!(
        ledger.spend_summary(0).unwrap().totals[0].amount_minor,
        12345
    );

    let connection = rusqlite::Connection::open(path).unwrap();
    let old_table: i64 = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='external_action_receipts')",
        [],
        |row| row.get(0),
    ).unwrap();
    assert_eq!(
        old_table, 0,
        "migration must remove the obsolete parallel history"
    );
    let unified_table: i64 = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='activity_records')",
        [],
        |row| row.get(0),
    ).unwrap();
    assert_eq!(unified_table, 1);
}

#[test]
fn v2_activity_migrates_atomically_and_gains_the_canonical_kind() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("actions.sqlite");
    let request = activity_request("receipt_v2", "sha256:v2", "confirmed", "confirmed");
    let mut value = serde_json::to_value(request.activity).unwrap();
    value.as_object_mut().unwrap().remove("kind");
    let raw = serde_json::to_string(&value).unwrap();

    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE schema_version (version INTEGER NOT NULL);
             INSERT INTO schema_version(version) VALUES (2);
             CREATE TABLE external_action_activity (
               activity_id TEXT PRIMARY KEY,
               intent_fingerprint TEXT NOT NULL UNIQUE,
               status TEXT NOT NULL,
               updated_at_ms INTEGER NOT NULL,
               currency TEXT,
               amount_minor INTEGER,
               activity_json TEXT NOT NULL
             );",
        )
        .unwrap();
    connection
        .execute(
            "INSERT INTO external_action_activity VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            rusqlite::params![
                "activity_receipt_v2",
                "sha256:v2",
                "confirmed",
                1000,
                "USD",
                12345,
                raw
            ],
        )
        .unwrap();
    drop(connection);

    let ledger = Ledger::open(&path).unwrap();
    let entries = ledger.list(10).unwrap().entries;
    assert_eq!(
        external_action(&entries[0]).kind,
        HarnActivityKind::ExternalAction
    );

    let connection = rusqlite::Connection::open(path).unwrap();
    let version: i64 = connection
        .query_row("SELECT version FROM schema_version", [], |row| row.get(0))
        .unwrap();
    let old_table: i64 = connection
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='external_action_activity')",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(version, SCHEMA_VERSION);
    assert_eq!(old_table, 0);
}

#[test]
fn provider_rejection_is_audited_without_counting_spend() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let request = activity_request(
        "receipt_rejected",
        "sha256:rejected",
        "rejected",
        "rejected",
    );
    ledger.record(&request.activity).unwrap();

    let entries = ledger.list(10).unwrap().entries;
    assert_eq!(entries.len(), 1);
    assert_eq!(external_action(&entries[0]).status.as_str(), "rejected");
    assert!(ledger.spend_summary(0).unwrap().totals.is_empty());
}

#[test]
fn permission_decisions_share_one_history_without_becoming_grants() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();
    let external = activity_request("receipt_1", "sha256:abc", "confirmed", "confirmed");
    let permission = permission_activity("permission-1", "request-1");

    assert!(ledger.record(&external.activity).unwrap().recorded);
    assert!(ledger.record_permission(&permission).unwrap().recorded);
    assert!(!ledger.record_permission(&permission).unwrap().recorded);

    let entries = ledger.list(10).unwrap().entries;
    assert_eq!(entries.len(), 2);
    assert!(matches!(entries[0], ActivityEntry::ToolPermission(_)));
    assert!(matches!(entries[1], ActivityEntry::ExternalAction(_)));
    assert_eq!(
        ledger.spend_summary(0).unwrap().totals[0].amount_minor,
        12_345
    );

    let mut altered = permission;
    altered.tool_name = "shell".to_string();
    assert_eq!(
        ledger.record_permission(&altered).unwrap_err(),
        "permission activity is immutable"
    );

    let mut inconsistent = permission_activity("permission-2", "request-2");
    inconsistent.grant.as_mut().unwrap().reusable = true;
    assert_eq!(
        ledger.record_permission(&inconsistent).unwrap_err(),
        "permission grant evidence is internally inconsistent"
    );
}

#[test]
fn receipt_boundary_rejects_unknown_outcomes_and_wrong_field_types() {
    let invalid_outcome = serde_json::from_value::<RecordRequest>(json!({
        "activity": {"schema":"harn.external_action_activity.v1", "status":"maybe"}
    }));
    assert!(invalid_outcome.is_err());

    let wrong_time = serde_json::from_value::<RecordRequest>(json!({
        "activity": {"schema":"harn.external_action_activity.v1", "updated_at_ms":"now"}
    }));
    assert!(wrong_time.is_err());

    let valid = activity_request("receipt_safe", "sha256:safe", "confirmed", "confirmed");
    let mut unknown = serde_json::to_value(valid).unwrap();
    unknown["activity"]["provider_payload"] = json!({"passenger_name": "must not persist"});
    assert!(serde_json::from_value::<RecordRequest>(unknown).is_err());
}

#[test]
fn policy_boundaries_reject_unknown_fields() {
    assert!(serde_json::from_value::<ActionRequest>(json!({
        "intentFingerprint":"sha256:abc", "provider":"duffel",
        "capability":"flights.book", "operation":"orders.create",
        "environment":"test", "adversarialReviewPassed":false,
        "authenticationAssurance":"session", "providerPayload":{}
    }))
    .is_err());
    assert!(serde_json::from_value::<ManagedPolicy>(json!({
        "forbidLiveAction": true
    }))
    .is_err());
    assert!(serde_json::from_value::<UserPolicy>(json!({
        "safetyReviewer": {"provider":"openai", "model":"reviewer", "fallback":true}
    }))
    .is_err());
}

#[test]
fn user_policy_file_loader_projects_only_its_typed_subtree() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("config.json");
    std::fs::write(
        &path,
        r#"{
            "theme":"dark",
            "externalActions":{
                "approvalMode":"adversarial_auto",
                "testAutoLimitMinor":12345
            }
        }"#,
    )
    .unwrap();
    let policy = load_user_policy(&path).expect("typed user-policy subtree");
    assert_eq!(policy.approval_mode, ApprovalMode::AdversarialAuto);
    assert_eq!(policy.test_auto_limit_minor, 12_345);

    std::fs::write(
        &path,
        r#"{"externalActions":{"approvalMode":"ask","unexpected":true}}"#,
    )
    .unwrap();
    assert!(load_user_policy(&path).is_err());
}

#[test]
fn managed_policy_file_loader_accepts_only_typed_root_or_envelope() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("managed-policy.json");
    std::fs::write(&path, r#"{"forbidAutoApproval":true}"#).unwrap();
    assert!(
        load_managed_policy(&path)
            .expect("typed root managed policy")
            .expect("present managed policy")
            .forbid_auto_approval
    );

    std::fs::write(
        &path,
        r#"{"owner":"example","externalActions":{"forbidLiveActions":true}}"#,
    )
    .unwrap();
    assert!(
        load_managed_policy(&path)
            .expect("typed managed-policy envelope")
            .expect("present managed policy")
            .forbid_live_actions
    );

    std::fs::write(&path, r#"{"externalActions":{"forbidLiveAction":true}}"#).unwrap();
    assert!(load_managed_policy(&path).is_err());
}

#[test]
fn shared_policy_cases_match_tui_projection() {
    let cases: PolicyCases = serde_json::from_str(include_str!(
        "../../../../Tests/BurinCoreTests/Fixtures/external-action-policy-cases.json"
    ))
    .expect("shared external-action policy fixture");
    assert_eq!(cases.schema, "burin.external_action_policy_cases.v1");
    assert!(!cases.cases.is_empty());
    for item in cases.cases {
        let actual = evaluate(&item.user, item.managed.as_ref(), &item.request);
        assert_eq!(actual.outcome, item.expected.outcome, "{} outcome", item.id);
        assert_eq!(
            actual.reason_code, item.expected.reason_code,
            "{} reason code",
            item.id
        );
    }
}

#[test]
fn permission_decisions_from_two_sessions_share_request_ids_without_colliding() {
    let temp = tempfile::tempdir().unwrap();
    let ledger = Ledger::open(temp.path().join("actions.sqlite")).unwrap();

    // Two sessions both open their run with `tc_1`; the ledger is shared per
    // Burin home, so before the session-scoped stable key this second insert
    // died on UNIQUE(kind, stable_key) and took the whole run down with it.
    let first = permission_activity("permission-1", "tc_1");
    let mut second = permission_activity("permission-2", "tc_1");
    second.requester.session_id = "session-2".to_string();

    assert!(ledger.record_permission(&first).unwrap().recorded);
    assert!(ledger.record_permission(&second).unwrap().recorded);
    assert_eq!(ledger.list(10).unwrap().entries.len(), 2);

    // A re-emission of one decision under a regenerated event id is a replay,
    // not a conflict, and reports the id the ledger already holds.
    let mut replay = permission_activity("permission-9", "tc_1");
    replay.occurred_at_ms = 9000;
    let result = ledger.record_permission(&replay).unwrap();
    assert!(!result.recorded);
    assert_eq!(result.activity_id, "permission-1");

    // The same request with different facts is still rejected.
    let mut conflicting = permission_activity("permission-3", "tc_1");
    conflicting.tool_name = "shell".to_string();
    assert_eq!(
        ledger.record_permission(&conflicting).unwrap_err(),
        "permission request already has a recorded decision"
    );
}

/// Two workers can record their first activity at the same moment. Each
/// opens a fresh ledger, and switching it to WAL needs an exclusive lock that
/// SQLite refuses at once under contention. Before the retry, about 70% of
/// these openings failed with "database is locked" and ended a worker's run.
#[test]
fn concurrent_first_opens_of_a_fresh_ledger_all_succeed() {
    for trial in 0..20 {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("external-actions.sqlite");
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(4));
        let openers: Vec<_> = (0..4)
            .map(|_| {
                let barrier = std::sync::Arc::clone(&barrier);
                let path = path.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    Ledger::open(path).map(|_| ())
                })
            })
            .collect();
        for opener in openers {
            let opened = opener.join().unwrap();
            assert!(opened.is_ok(), "trial {trial}: {opened:?}");
        }
    }
}
