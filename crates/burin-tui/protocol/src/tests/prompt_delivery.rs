use super::*;

#[test]
fn builds_session_prompt_delivery_params() {
    let content = vec![json!({ "type": "text", "text": "steer this way" })];
    assert_eq!(
        session_prompt_delivery_params(
            "s1",
            PromptDelivery::Steer,
            content.clone(),
            Some("m-1"),
            None
        ),
        json!({
            "sessionId": "s1",
            "prompt": content,
            "delivery": "steer",
            "messageId": "m-1",
        }),
    );
    assert_eq!(cancel_request_params(42), json!({ "requestId": 42 }),);
}

#[test]
fn explicit_retarget_carries_the_runtime_goal_contract() {
    let value = session_prompt_delivery_params(
        "s1",
        PromptDelivery::Steer,
        vec![json!({"type": "text", "text": "explain this file"})],
        Some("m-2"),
        Some("Explain this file without changes."),
    );
    assert_eq!(
        value["_meta"]["harn"]["goal"],
        json!({"objective": "Explain this file without changes."})
    );
    assert_eq!(value["delivery"], "steer");
    assert_eq!(value["messageId"], "m-2");
}
