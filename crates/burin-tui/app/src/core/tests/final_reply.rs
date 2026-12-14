use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_state::MessageRole;
use serde_json::json;

#[test]
fn captured_whole_reply_does_not_repeat_the_interactive_segments() {
    let root = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _requests) = ChannelTransport::for_test();
    let responder = burin_tui_host::BurinHostResponder::new(root.path());
    let mut app = App::new_with_project_root(root.path().to_string_lossy());
    app.active_prompt_id = Some(5);
    for frame in [
        json!({"jsonrpc":"2.0", "method":"session/update", "params":{
            "sessionId":"segmented-reply", "update":{"sessionUpdate":"call_progress",
                "content":{"call_id":"first", "visible_text":"Added subtract. "}}
        }}),
        json!({"jsonrpc":"2.0", "method":"session/update", "params":{
            "sessionId":"segmented-reply", "update":{"sessionUpdate":"call_progress",
                "content":{"call_id":"second", "visible_text":"Verified it."}}
        }}),
        json!({"jsonrpc":"2.0", "id":42, "method":"host/call", "params":{
            "name":"runtime.set_result", "args":{"text":"Added subtract. Verified it."}
        }}),
        json!({"jsonrpc":"2.0", "id":5, "result":{"stopReason":"end_turn"}}),
    ] {
        handle_frame(
            &mut app,
            &transport,
            &responder,
            true,
            &frame.to_string(),
            &mut |_| Ok(()),
        )
        .unwrap();
    }
    let messages = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .map(|message| message.text.as_str())
        .collect::<Vec<_>>();
    assert_eq!(messages, ["Added subtract. ", "Verified it."]);
    assert!(
        app.turn_final_reply.is_some(),
        "the real host capture must fire"
    );
    assert!(
        app.active_prompt_id.is_none(),
        "the matching response must finish"
    );
}
