use super::*;

#[test]
fn a_replayed_user_message_decodes_to_its_prompt_text_and_a_live_one_does_not() {
    // `session/load` replays saved prompts as `user_message` updates marked
    // `_meta.harn.replayed`; routing them to the unmodeled bucket left a
    // resumed conversation with no prompts on screen (bc#9208).
    let replayed = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"m1",
            "content":[{"type":"text","text":"Fix the parser."}],
            "_meta":{"harn":{"replayed":true}}}}}"#;
    match decode_frame(replayed) {
        RenderEvent::ReplayedUserMessage {
            session_id, text, ..
        } => {
            assert_eq!(session_id, "s1");
            assert_eq!(text, "Fix the parser.");
        }
        other => panic!("expected ReplayedUserMessage, got {other:?}"),
    }
    let live = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"m2",
            "content":[{"type":"text","text":"steer"}]}}}"#;
    assert!(
        matches!(decode_frame(live), RenderEvent::SessionUpdateOther { .. }),
        "a live user_message echo stays unmodeled; the submit already drew it"
    );
    let anchored = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"m3",
            "historySourceEventId":"evt-7","content":[{"type":"text","text":"go"}]}}}"#;
    match decode_frame(anchored) {
        RenderEvent::UserMessageAnchor {
            message_id,
            history_source_event_id,
            ..
        } => {
            assert_eq!(message_id.as_deref(), Some("m3"));
            assert_eq!(history_source_event_id, "evt-7");
        }
        other => panic!("expected UserMessageAnchor, got {other:?}"),
    }
}
