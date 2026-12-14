use super::*;

#[test]
fn builds_session_prompt_content_params() {
    let prompt = vec![
        json!({ "type": "text", "text": "read this" }),
        json!({ "type": "resource_link", "name": "a.txt", "uri": "file:///tmp/a.txt" }),
    ];
    assert_eq!(
        session_prompt_content_params("s1", prompt.clone()),
        json!({ "sessionId": "s1", "prompt": prompt }),
    );
}

#[test]
fn empty_text_uses_an_empty_content_list_without_changing_whitespace() {
    for text in ["", " ", "\n", "read this"] {
        let expected = if text.is_empty() {
            json!([])
        } else {
            json!([{ "type": "text", "text": text }])
        };
        assert_eq!(session_prompt_params("s1", text)["prompt"], expected);
    }
}

#[test]
fn prompt_and_delivery_remove_empty_text_and_preserve_other_content_in_order() {
    let content = vec![
        json!({ "type": "text", "text": "" }),
        json!({ "type": "image", "data": "Zm9v", "mimeType": "image/jpeg" }),
        json!({ "type": "text", "text": " \n" }),
        json!({ "type": "resource_link", "name": "a.txt", "uri": "file:///tmp/a.txt" }),
        json!({ "type": "text", "text": "" }),
    ];
    let expected = json!([content[1], content[2], content[3]]);
    assert_eq!(
        session_prompt_content_params("s1", content.clone())["prompt"],
        expected
    );
    for delivery in [PromptDelivery::Steer, PromptDelivery::Queue] {
        assert_eq!(
            session_prompt_delivery_params("s1", delivery, content.clone(), Some("m"), None)
                ["prompt"],
            expected
        );
    }
}

#[test]
fn delivery_keeps_unknown_and_malformed_content_for_the_runtime_to_validate() {
    let content = vec![
        json!({ "type": "future", "text": "" }),
        json!({ "type": "text", "text": 0 }),
        json!({ "type": "image", "text": "" }),
    ];
    assert_eq!(
        session_prompt_delivery_params(
            "s1",
            PromptDelivery::Queue,
            content.clone(),
            Some("m"),
            None
        )["prompt"],
        json!(content)
    );
}
