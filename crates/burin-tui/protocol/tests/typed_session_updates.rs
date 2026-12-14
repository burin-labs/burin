//! Protocol-drift gate for Harn's typed `session/update` payloads.
//!
//! Each fixture is one canonical adapter-shaped frame carrying every required
//! identity field Harn's schema declares, with a value unique to that field.
//! The gate holds three claims at once:
//!
//! 1. every advertised kind decodes through its generated struct — nothing
//!    Harn advertises reaches the product as an untyped update;
//! 2. every required identity field survives the decode — a field Harn adds
//!    is absent from these fixtures, so its kind stops decoding here before
//!    it can be silently dropped in the product;
//! 3. a frame missing one required identity field is refused, not
//!    half-decoded.
//!
//! Claim 2 is the one that fails on drift, so the fixtures are written by
//! hand from the schema rather than generated from it: a fixture built from
//! the same source it is checked against would pass vacuously.

use burin_tui_protocol::{
    decode_harn_extension, typed_payload_kind, HarnExtensionPayload,
    HARN_TYPED_SESSION_UPDATE_KINDS,
};
use serde_json::{json, Value};

/// One canonical frame per advertised kind. `sentinel` names the required
/// identity values that must survive the decode.
fn fixtures() -> Vec<(&'static str, Value)> {
    vec![
        (
            "artifact",
            harn(json!({
                "artifactId": "identity-artifact-id",
                "title": "identity-artifact-title",
                "spec": {"kind": "identity-artifact-spec"},
                "metadata": {"source": "identity-artifact-metadata"},
                "provenance": {"tool": "identity-artifact-provenance"},
            })),
        ),
        (
            "available_commands_update",
            // The only advertised extension whose identity rides at the
            // update root rather than under `_meta.harn`.
            json!({
                "sessionUpdate": "available_commands_update",
                "availableCommands": [{"name": "identity-available-commands"}],
            }),
        ),
        (
            "inference_speed",
            harn(json!({
                "callId": "identity-inference-speed-call-id",
                "provider": "identity-inference-speed-provider",
                "model": "identity-inference-speed-model",
                "phase": "responding",
                "isFinal": false,
                "elapsedMs": 1200,
                "outputTokens": 48,
                "tokenSource": "provider",
            })),
        ),
        (
            "state_update",
            // A turn Harn opened for a prompt delivery reports its state at
            // the update root; no request spans that turn. `state` is a closed
            // choice, so the stop reason carries the identity value.
            json!({
                "sessionUpdate": "state_update",
                "state": "idle",
                "stopReason": "identity-state-update-stop-reason",
            }),
        ),
        (
            "fs_watch",
            harn(json!({
                "subscriptionId": "identity-subscription-id",
                "events": [{"path": "identity-fs-watch-events"}],
            })),
        ),
        (
            "handoff",
            harn(json!({
                "handoffId": "identity-handoff-id",
                "artifactId": "identity-handoff-artifact-id",
                "handoff": {"summary": "identity-handoff-body"},
            })),
        ),
        (
            "hitl_request",
            harn(json!({
                "requestId": "identity-hitl-request-id",
                "kind": "identity-hitl-request-kind",
                "payload": {"prompt": "identity-hitl-request-payload"},
            })),
        ),
        (
            "hitl_resolved",
            harn(json!({
                "requestId": "identity-hitl-resolved-id",
                "kind": "identity-hitl-resolved-kind",
                "outcome": {"decision": "identity-hitl-resolved-outcome"},
            })),
        ),
        (
            "live_session_client",
            harn(json!({
                "action": "identity-live-session-action",
                "state": {"phase": "identity-live-session-state"},
            })),
        ),
        (
            "log",
            harn(json!({
                "message": "identity-log-message",
                "level": "identity-log-level",
            })),
        ),
        (
            "progress",
            harn(json!({
                "message": "identity-progress-message",
                "phase": "identity-progress-phase",
            })),
        ),
        (
            "reminder_emitted",
            harn(json!({
                "reminder": {
                    "reminderId": "identity-reminder-id",
                    "tags": ["identity-reminder-tag"],
                    "body": "identity-reminder-body",
                    "roleHint": "system",
                    "renderedRole": "system",
                    "source": "hook",
                    "ttlTurns": null,
                },
            })),
        ),
        (
            "skill_activated",
            harn(json!({
                "skillName": "identity-skill-activated-name",
                "iteration": 7,
            })),
        ),
        (
            "skill_deactivated",
            harn(json!({
                "skillName": "identity-skill-deactivated-name",
            })),
        ),
        (
            "skill_narrow",
            harn(json!({
                "removedTools": ["identity-skill-narrow-removed"],
                "remainingTools": ["identity-skill-narrow-remaining"],
            })),
        ),
        (
            "skill_scope_tools",
            harn(json!({
                "skillName": "identity-skill-scope-name",
                "allowedTools": ["identity-skill-scope-allowed"],
            })),
        ),
        (
            "stance_transition",
            harn(json!({
                "phase": "identity-stance-phase",
            })),
        ),
        (
            "tool_search_query",
            harn(json!({
                "toolUseId": "identity-tool-search-query-use-id",
                "name": "identity-tool-search-query-name",
                "query": {"query": "identity-tool-search-query-text"},
            })),
        ),
        (
            "tool_search_result",
            harn(json!({
                "toolUseId": "identity-tool-search-result-use-id",
                "promoted": ["identity-tool-search-result-promoted"],
            })),
        ),
        (
            "transcript_compacted",
            // Every key the tightened schema requires, hand-copied from
            // harn's `spec/protocol-artifacts/schemas/acp-session-update.schema.json`,
            // where `_meta.harn` went from three required keys to nineteen
            // (harn 0b04f026bd). The pin models only some of them and treats
            // the rest as optional, so a three-key body decodes under the pin
            // and cannot decode under the candidate. Extra keys decode fine
            // under the pin, which is what makes one body serve both.
            //
            // Only the keys the PIN also models carry an `identity-` value.
            // The sentinel walk re-serializes through whichever struct is
            // compiled in, so an identity value on a key the pin does not
            // model would be dropped on the way back and read as the drift
            // this gate exists to catch.
            harn(json!({
                "mode": "identity-transcript-compacted-mode",
                "strategy": "identity-transcript-compacted-strategy",
                "snapshotAssetId": "identity-transcript-compacted-asset",
                "reason": "identity-transcript-compacted-reason",
                "receiptId": "identity-transcript-compacted-receipt",
                "schemaVersion": 1,
                "engineStrategy": "identity-transcript-compacted-engine-strategy",
                "requestedStrategy": "transcript-compacted-requested-strategy",
                "resolvedThresholdTokens": 4096,
                "thresholdSource": "transcript-compacted-threshold-source",
                "hardLimitTokens": 8192,
                "archivedMessages": 12,
                "estimatedTokensBefore": 2000,
                "estimatedTokensAfter": 400,
                "instructionMode": "identity-transcript-compacted-instruction-mode",
                "instructionSource": "identity-transcript-compacted-instruction-source",
                "compactionPolicy": {"policy": "identity-transcript-compacted-policy"},
                "recap": {"summary": "identity-transcript-compacted-recap"},
                "sourceMeasurement": {"source": "transcript-compacted-source-measurement"},
            })),
        ),
        (
            "transcript_projected",
            harn(json!({
                "policy": "identity-transcript-projected-policy",
                "reason": "identity-transcript-projected-reason",
            })),
        ),
        (
            "worker_update",
            harn(json!({
                "workerId": "identity-worker-id",
                "event": "identity-worker-event",
                "status": "identity-worker-status",
                "terminal": false,
                "metadata": {"task": "identity-worker-metadata"},
            })),
        ),
    ]
    .into_iter()
    .map(|(kind, mut update): (&'static str, Value)| {
        update["sessionUpdate"] = Value::String(kind.to_string());
        (kind, update)
    })
    .collect()
}

/// Wrap one `_meta.harn` body in the update envelope Harn actually emits.
/// `sessionUpdate` is stamped by [`fixtures`].
fn harn(body: Value) -> Value {
    json!({ "_meta": { "harn": body } })
}

/// The unique values a fixture put in required identity positions.
fn identity_sentinels(update: &Value) -> Vec<String> {
    fn walk(value: &Value, found: &mut Vec<String>) {
        match value {
            Value::String(text) if text.starts_with("identity-") => found.push(text.clone()),
            Value::Array(items) => items.iter().for_each(|item| walk(item, found)),
            Value::Object(entries) => entries.values().for_each(|entry| walk(entry, found)),
            _ => {}
        }
    }
    let mut found = Vec::new();
    walk(update, &mut found);
    found
}

#[test]
fn every_advertised_kind_has_a_fixture() {
    let mut covered: Vec<&str> = fixtures().iter().map(|(kind, _)| *kind).collect();
    covered.sort_unstable();
    let mut advertised: Vec<&str> = HARN_TYPED_SESSION_UPDATE_KINDS.to_vec();
    advertised.sort_unstable();
    assert_eq!(
        covered, advertised,
        "every advertised typed session update needs a canonical fixture"
    );
}

#[test]
fn every_advertised_kind_decodes_through_its_generated_struct() {
    for (kind, update) in fixtures() {
        match decode_harn_extension(&update) {
            HarnExtensionPayload::Typed(payload) => assert_eq!(
                typed_payload_kind(&payload),
                kind,
                "{kind} decoded as a different typed payload"
            ),
            other => panic!("{kind} did not decode through its generated struct: {other:?}"),
        }
    }
}

#[test]
fn no_required_identity_field_is_dropped_by_the_decode() {
    for (kind, update) in fixtures() {
        let expected = identity_sentinels(&update);
        assert!(
            !expected.is_empty(),
            "{kind} fixture carries no identity value, so this assertion would pass vacuously"
        );
        let HarnExtensionPayload::Typed(payload) = decode_harn_extension(&update) else {
            panic!("{kind} did not decode");
        };
        let round_tripped =
            serde_json::to_value(payload.as_ref()).expect("typed payload re-serializes");
        let carried = identity_sentinels(&round_tripped);
        for value in expected {
            assert!(
                carried.contains(&value),
                "{kind} dropped `{value}` — the generated struct does not carry it, \
                 so the product cannot read it"
            );
        }
    }
}

/// Keys a fixture carries for the candidate's sake, which the pin still
/// treats as optional.
///
/// Whether removing one of these refuses is a fact about which runtime is
/// compiled in, not about the contract, so asserting either way would assert
/// the pin. They are named here by hand rather than derived, and the list
/// shrinks to nothing once the pin is the runtime that requires them.
const OPTIONAL_UNDER_THE_CURRENT_PIN: &[(&str, &str)] = &[
    ("transcript_compacted", "reason"),
    ("transcript_compacted", "receiptId"),
    ("transcript_compacted", "schemaVersion"),
    ("transcript_compacted", "engineStrategy"),
    ("transcript_compacted", "requestedStrategy"),
    ("transcript_compacted", "resolvedThresholdTokens"),
    ("transcript_compacted", "thresholdSource"),
    ("transcript_compacted", "hardLimitTokens"),
    ("transcript_compacted", "archivedMessages"),
    ("transcript_compacted", "estimatedTokensBefore"),
    ("transcript_compacted", "estimatedTokensAfter"),
    ("transcript_compacted", "instructionMode"),
    ("transcript_compacted", "instructionSource"),
    ("transcript_compacted", "compactionPolicy"),
    ("transcript_compacted", "recap"),
    ("transcript_compacted", "sourceMeasurement"),
];

#[test]
fn a_missing_required_identity_field_is_refused_not_half_decoded() {
    // Negative control for the claim above: the decode must reject, so a
    // fixture that silently lost a field could not read as a pass.
    for (kind, update) in fixtures() {
        let Some(harn_body) = update.pointer("/_meta/harn").and_then(Value::as_object) else {
            continue;
        };
        let mut exercised = 0usize;
        for field in harn_body.keys() {
            if OPTIONAL_UNDER_THE_CURRENT_PIN.contains(&(kind, field.as_str())) {
                continue;
            }
            let mut broken = update.clone();
            broken
                .pointer_mut("/_meta/harn")
                .and_then(Value::as_object_mut)
                .expect("fixture carries a harn body")
                .remove(field);
            assert!(
                matches!(
                    decode_harn_extension(&broken),
                    HarnExtensionPayload::Refused(_)
                ),
                "{kind} without `{field}` must be refused, not decoded"
            );
            exercised += 1;
        }
        assert!(
            exercised > 0,
            "{kind} has every key exempted, so this kind's negative control asserts nothing"
        );
    }
}

/// The exemption list above is the one way this gate can quietly stop
/// asserting, so it is held to the fixtures rather than trusted.
///
/// A key that leaves a fixture, or is renamed, must take its exemption with
/// it. Without this, a stale entry keeps excusing a key nobody carries any
/// more and the gate weakens without anything going red.
#[test]
fn every_pin_exemption_names_a_key_a_fixture_actually_carries() {
    let fixtures = fixtures();
    for (kind, field) in OPTIONAL_UNDER_THE_CURRENT_PIN {
        let carried = fixtures
            .iter()
            .find(|(name, _)| name == kind)
            .and_then(|(_, update)| update.pointer("/_meta/harn"))
            .and_then(Value::as_object)
            .is_some_and(|body| body.contains_key(*field));
        assert!(
            carried,
            "`{kind}` has no `{field}`, so its pin exemption is stale and excuses nothing"
        );
    }
}

#[test]
fn an_unadvertised_discriminator_is_unmodeled_not_refused() {
    // `call_progress` is a real Harn vendor update that is deliberately not a
    // typed extension. Telling it apart from a contract violation is what
    // lets the product forward one and report the other.
    let update = json!({"sessionUpdate": "call_progress", "visibleDelta": "hello"});
    assert_eq!(
        decode_harn_extension(&update),
        HarnExtensionPayload::Unmodeled
    );
}

// The candidate runtime's own contract checks, vendored verbatim. See the
// fixture's header for the three mechanical edits and the revision.
include!("fixtures/candidate_transcript_compacted_contract.rs");

/// The exemptions above stop the pin's decoder being asked a question only
/// the candidate schema requires. This compiles that candidate's required
/// fields as a consumer-side contract.
///
/// Without it the exemption list would be the whole story in CI: the pin
/// treats those sixteen keys as optional, so nothing here would notice a
/// candidate that stopped requiring one, and the gate would assert the pin
/// alone. The fixture is generated from the candidate revision's canonical
/// ACP session-update schema, the same source Harn uses to generate its typed
/// decoder. Harn's generator tests verify the decoder's required-field
/// refusals; these consumer tests keep the candidate schema contract visible
/// to Burin's protocol drift gate.
#[test]
fn the_candidate_refuses_a_frame_missing_a_key_the_pin_exempts() {
    let update = fixtures()
        .into_iter()
        .find(|(kind, _)| *kind == "transcript_compacted")
        .map(|(_, update)| update)
        .expect("the compaction fixture");
    candidate_transcript_compacted_contract(&update)
        .expect("the fixture as written must satisfy the candidate contract");

    for (kind, field) in OPTIONAL_UNDER_THE_CURRENT_PIN {
        assert_eq!(
            *kind, "transcript_compacted",
            "this arm only vendors the compaction contract"
        );
        let mut broken = update.clone();
        broken
            .pointer_mut("/_meta/harn")
            .and_then(Value::as_object_mut)
            .expect("fixture carries a harn body")
            .remove(*field);
        let refusal = candidate_transcript_compacted_contract(&broken).expect_err(&format!(
            "the candidate must refuse a frame without `{field}`"
        ));
        assert!(
            refusal.to_string().contains(field),
            "the candidate's refusal for `{field}` must name it, got: {refusal}"
        );
    }
}

/// Positive control for the arm above: a contract that refused everything,
/// or one whose checks had been dropped, would pass it just as well.
#[test]
fn the_vendored_candidate_contract_accepts_a_complete_frame_and_names_every_key() {
    let contract = include_str!("fixtures/candidate_transcript_compacted_contract.rs");
    for (_, field) in OPTIONAL_UNDER_THE_CURRENT_PIN {
        assert!(
            contract.contains(&format!("_meta.harn.{field} is required")),
            "the vendored candidate contract has no required check for `{field}`, \
             so exempting it here excuses something nothing else asserts"
        );
    }
    let complete = fixtures()
        .into_iter()
        .find(|(kind, _)| *kind == "transcript_compacted")
        .map(|(_, update)| update)
        .expect("the compaction fixture");
    assert!(
        candidate_transcript_compacted_contract(&complete).is_ok(),
        "a contract that refuses its own complete frame is refusing everything"
    );
}

#[test]
fn the_vendored_candidate_contract_refuses_an_additional_root_property() {
    let mut update = fixtures()
        .into_iter()
        .find(|(kind, _)| *kind == "transcript_compacted")
        .map(|(_, update)| update)
        .expect("the compaction fixture");
    update["unexpected"] = json!(true);
    let refusal = candidate_transcript_compacted_contract(&update)
        .expect_err("the canonical schema closes the session-update object");
    assert!(
        refusal.to_string().contains("additional property"),
        "the refusal must identify the closed-object rule, got: {refusal}"
    );
}

/// The receipt the app's compaction cases are built from, held to the same
/// candidate contract on every pull request.
///
/// WHY THIS IS HERE AND NOT ONLY IN THOSE CASES. Each of those payloads used
/// to be written to name the keys its own assertion reads, which left every
/// one of them short of the required set in a different way. Nothing could
/// see it: the pin models most of these keys as optional, and the candidate's
/// contract is compiled only where a candidate exists, so a payload the
/// candidate refuses still decoded and passed here. The candidate that took
/// `_meta.harn` to nineteen required keys refused two of them, and the first
/// build to say so was a repin rehearsal.
///
/// The removal loop is the part that keeps working. It asserts every key the
/// shared receipt carries is one the contract requires, so a key dropped from
/// the fixture reds here, and it fails the moment the candidate's required
/// set grows past what the fixture states.
#[test]
fn the_shared_app_receipt_states_the_candidate_contract() {
    let receipt: Value = serde_json::from_str(include_str!(
        "../../../../test-fixtures/transcript-compacted-receipt.canonical.json"
    ))
    .expect("the shared receipt is valid JSON");
    let frame =
        |harn: &Value| json!({"sessionUpdate": "transcript_compacted", "_meta": {"harn": harn}});
    candidate_transcript_compacted_contract(&frame(&receipt))
        .expect("the shared receipt must satisfy the candidate contract as written");

    let keys: Vec<String> = receipt
        .as_object()
        .expect("the receipt is an object")
        .keys()
        .cloned()
        .collect();
    assert!(
        !keys.is_empty(),
        "an empty receipt would pass this vacuously"
    );
    for key in keys {
        let mut short = receipt.clone();
        short
            .as_object_mut()
            .expect("the receipt is an object")
            .remove(&key);
        let refusal = candidate_transcript_compacted_contract(&frame(&short)).expect_err(&format!(
            "the contract does not require `{key}`, so the shared receipt should not carry it"
        ));
        assert!(
            refusal.to_string().contains(&key),
            "the refusal for `{key}` must name it, got: {refusal}"
        );
    }
}
