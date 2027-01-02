use super::*;

#[test]
fn malformed_canonical_input_fails_closed() {
    let responder = LocalHostResponder::new();
    let HostResponse::Ok(result) = responder.respond(
        method::SESSION_REQUEST_PERMISSION,
        &json!({
            "requestId": "request-unsafe",
            "toolCall": { "toolCallId": "call-unsafe" }
        }),
    ) else {
        panic!("request_permission must return Ok");
    };
    assert_eq!(result, permission_cancelled_outcome());
}

#[test]
fn malformed_request_preserves_a_safe_locator() {
    let decoded = decode_permission_request(&json!({
        "requestId": "request\u{1b}]8;;unsafe",
        "toolCall": { "toolCallId": "call-unsafe" }
    }));
    let DecodedPermissionRequest::Invalid(ref diagnostic) = decoded else {
        panic!("malformed request must remain invalid");
    };
    assert_eq!(diagnostic.locator(), Some("request request??8??unsafe"));
    assert_eq!(
        decoded.resolve_or_cancel(|_| Some(permission_selected_outcome("grant"))),
        permission_cancelled_outcome(),
    );
}

#[test]
fn optional_acp_fields_remain_optional() {
    let fields = valid_permission_fields(&json!({
        "sessionId": "s1",
        "toolCall": { "toolCallId": "t1" },
        "options": [
            { "optionId": "once", "name": "Allow once", "kind": "allow_once" }
        ]
    }));
    assert_eq!(fields.tool_name, None);
    assert_eq!(fields.raw_input, None);
    assert_eq!(fields.request_id, "t1");
    assert_eq!(fields.tool_description, None);
    assert_eq!(fields.risk_reason, None);
}

fn fields_with_policy(policy: Value) -> PermissionRequestFields {
    valid_permission_fields(&json!({
        "sessionId": "raw-session-42",
        "toolCall": { "toolCallId": "raw-call-42", "title": "run", "_meta": {
            "harn": { "policyDecision": policy }
        } },
        "options": []
    }))
}

#[test]
fn reviewer_hold_keeps_raw_rationale_and_existing_normalization() {
    for (rationale, expected) in [
        (
            json!("  RAW {placeholder} 100% rationale\n"),
            Some("RAW {placeholder} 100% rationale".into()),
        ),
        (json!(" \n\t "), None),
        (Value::Null, None),
        (json!(42), None),
    ] {
        let fields = fields_with_policy(json!({"auto_review": {
            "approved": false, "reviewer_answered": true, "rationale": rationale
        }}));
        assert_eq!(
            fields.risk_reason,
            Some(PermissionHoldReason::ReviewerDeclined {
                rationale: expected
            })
        );
        assert_eq!(fields.tool_call_id, "raw-call-42");
    }
}

#[test]
fn absent_unanswered_approved_and_malformed_reviews_do_not_become_declines() {
    for policy in [
        json!({}),
        json!({"auto_review": null}),
        json!({"auto_review": {"approved": false}}),
        json!({"auto_review": {"reviewer_answered": true}}),
        json!({"auto_review": {"approved": false, "reviewer_answered": false, "rationale": "RAW"}}),
        json!({"auto_review": {"approved": true, "reviewer_answered": true, "rationale": "RAW"}}),
        json!({"auto_review": {"approved": "false", "reviewer_answered": true}}),
    ] {
        assert_eq!(
            fields_with_policy(policy.clone()).risk_reason,
            None,
            "{policy}"
        );
    }
}

#[test]
fn lethal_trifecta_policy_reason_retains_priority_and_raw_text() {
    let mut policy = json!({
        "risk_labels": ["lethal_trifecta"],
        "reason": "  RAW {policy} 100% reason\n",
        "auto_review": {"approved": false, "reviewer_answered": true, "rationale": "other rationale"}
    });
    assert_eq!(
        fields_with_policy(policy.clone()).risk_reason,
        Some(PermissionHoldReason::Policy(
            "  RAW {policy} 100% reason\n".into()
        ))
    );
    policy.as_object_mut().unwrap().remove("reason");
    assert_eq!(fields_with_policy(policy).risk_reason, None);
}

#[test]
fn every_named_authority_but_the_folder_question_is_the_persons_alone() {
    for (metadata, expected, shown) in [
        (
            json!({"authority": "mode", "mode": "ask"}),
            true,
            Some("ask"),
        ),
        (json!({"authority": "made_up_later"}), true, None),
        (json!({"authority": 7}), true, None),
        (
            json!({"authority": "workspace_trust", "mode": "plan"}),
            true,
            Some("plan"),
        ),
        (json!({"authority": "workspace_trust"}), false, None),
        (json!({"authority": null}), false, None),
        (json!({}), false, None),
    ] {
        let fields = fields_with_policy(json!({
            "reason": "the rule's sentence", "required_approval": {"metadata": metadata}
        }));
        assert_eq!(
            fields.person_only.as_deref(),
            expected.then_some("the rule's sentence"),
            "{metadata}"
        );
        let hold = match shown {
            Some(mode) => Some(PermissionHoldReason::Mode(mode.into())),
            None => expected.then(|| PermissionHoldReason::Policy("the rule's sentence".into())),
        };
        assert_eq!(fields.risk_reason, hold, "{metadata}");
    }
}
