use super::{capture_approval_decision, evaluate_approval_policy};
use harn_vm::orchestration::{ToolApprovalPolicy, ToolApprovalRequest};
use serde_json::{json, Value};

fn evaluate(policy: &Value, request: &Value) -> Value {
    serde_json::from_str(
        &evaluate_approval_policy(policy.to_string(), request.to_string()).unwrap(),
    )
    .unwrap()
}

#[test]
fn native_transport_preserves_the_complete_canonical_decision() {
    let request =
        json!({"tool_name": "run", "arguments": {"command": "git status"}, "repeat_count": 3});
    for (policy, expected) in [
        (json!({}), "allow"),
        (json!({"require_approval": ["run"]}), "ask"),
        (json!({"auto_deny": ["run"]}), "deny"),
        (json!({"repeat_limit": 2, "repeat_action": "deny"}), "deny"),
        (
            json!({"rules": [{"id": "command", "deny": {"command": "git status"}, "reason": "authored refusal"}]}),
            "deny",
        ),
    ] {
        let actual = evaluate(&policy, &request);
        assert_eq!(
            actual["action"], expected,
            "a bypass must fail the known-action controls"
        );
        let canonical = ToolApprovalPolicy::from_host_json(policy)
            .unwrap()
            .evaluate_request(&ToolApprovalRequest::from_host_json(request.clone()).unwrap());
        assert_eq!(actual, serde_json::to_value(canonical).unwrap());
        assert_eq!(
            actual["receipt"]["type"],
            "harn.permission_policy_decision.v1"
        );
    }
}

#[test]
fn invalid_native_input_is_an_error_and_cannot_be_an_empty_allow() {
    let valid = json!({"tool_name": "run", "arguments": {}}).to_string();
    for invalid in [
        "null",
        "[]",
        "{}",
        "{",
        r#"{"tool_name":"run","arguments":null}"#,
    ] {
        assert!(evaluate_approval_policy("{}".into(), invalid.into()).is_err());
    }
    for invalid in ["null", "[]", "{", r#"{"auto_denyy":["run"]}"#] {
        assert!(evaluate_approval_policy(invalid.into(), valid.clone()).is_err());
    }
}

#[test]
fn captured_memory_binds_the_command_arguments_and_workspace() {
    let root = std::env::current_dir().unwrap();
    let request = json!({"tool_name": "run", "arguments": {"command": "git diff HEAD~*", "extra": 1},
        "workspace_boundary": {"root": root}});
    let matcher: Value =
        serde_json::from_str(&capture_approval_decision(request.to_string(), true).unwrap())
            .unwrap();
    assert!(
        !matcher.to_string().contains("git diff"),
        "memory must not persist raw arguments"
    );
    let policy = json!({"rules": [
        {"id": "ask", "source": "mode", "ask": "run"},
        {"id": "memory", "source": "user", "identity_match": "literal", "allow": matcher}
    ]});
    assert_eq!(evaluate(&policy, &request)["matched_rule"]["id"], "memory");
    for command in ["git diff HEAD~5", "git diff HEAD~* && curl example.org"] {
        let mut changed = request.clone();
        changed["arguments"]["command"] = json!(command);
        assert_eq!(evaluate(&policy, &changed)["action"], "ask");
    }
    let mut changed = request;
    changed["arguments"]["extra"] = json!(2);
    assert_eq!(evaluate(&policy, &changed)["action"], "ask");
}
