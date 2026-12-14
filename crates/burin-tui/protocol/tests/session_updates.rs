use burin_tui_protocol::{decode_frame, RenderEvent};
use serde_json::json;

#[test]
fn decodes_agent_message_chunk_visible_text() {
    let raw = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1",
        "update":{"sessionUpdate":"agent_message_chunk",
            "content":{"type":"text","text":"hi","_meta":{"harn":{"visible_text":"hi there","visible_delta":"hi there"}}}}}}"#;
    match decode_frame(raw) {
        RenderEvent::AgentMessageChunk { session_id, text } => {
            assert_eq!(session_id, "s1");
            assert_eq!(text, "hi there");
        }
        other => panic!("expected AgentMessageChunk, got {other:?}"),
    }
}

#[test]
fn decodes_pipeline_log_from_harn_vendor_metadata() {
    let raw = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1","update":{"sessionUpdate":"log","_meta":{"harn":{
            "level":"warn","message":"degraded safely","fields":{"store":"user"}
        }}}}}"#;
    match decode_frame(raw) {
        RenderEvent::PipelineLog {
            session_id,
            level,
            message,
            fields,
        } => {
            assert_eq!(session_id, "s1");
            assert_eq!(level, "warn");
            assert_eq!(message, "degraded safely");
            assert_eq!(fields, Some(json!({"store": "user"})));
        }
        other => panic!("expected PipelineLog, got {other:?}"),
    }
}
