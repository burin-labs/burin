//! Decoding `tool_call_update`: its payloads, its Harn metadata, and the
//! replayed form that carries its typed facts beside the text.

use super::*;

#[test]
fn decodes_tool_call_raw_payloads() {
    let raw = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1",
        "update":{"sessionUpdate":"tool_call_update",
            "toolCallId":"t1",
            "title":"edit",
            "status":"completed",
            "rawInput":{"path":"src/lib.rs","old_string":"old","new_string":"new"},
            "rawOutput":{"summary":"Edited src/lib.rs"}}}}"#;
    match decode_frame(raw) {
        RenderEvent::ToolCallUpdate {
            session_id,
            tool_call_id,
            tool_name,
            status,
            raw_input,
            raw_output,
            error_category,
            mutation_status,
        } => {
            assert_eq!(session_id, "s1");
            assert_eq!(tool_call_id, "t1");
            assert_eq!(tool_name.as_deref(), Some("edit"));
            assert_eq!(status, "completed");
            assert_eq!(raw_input.unwrap()["path"], json!("src/lib.rs"));
            assert_eq!(raw_output.unwrap()["summary"], json!("Edited src/lib.rs"));
            assert_eq!(error_category, None, "a success carries no category");
            assert_eq!(mutation_status, None);
        }
        other => panic!("expected ToolCallUpdate, got {other:?}"),
    }
}

/// Harn classifies a tool failure and ships the class under
/// `_meta.harn.errorCategory`. Dropping it forced hosts to guess why a call
/// failed, which is how a stop explanation ends up asserting a cause the run
/// never had (bc#5347).
#[test]
fn decodes_tool_call_error_category_from_harn_meta() {
    let raw = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1",
        "update":{"sessionUpdate":"tool_call_update",
            "toolCallId":"t1",
            "title":"bash",
            "status":"failed",
            "_meta":{"harn":{"errorCategory":"permission_denied","mutationStatus":"not_applied"}}}}}"#;
    match decode_frame(raw) {
        RenderEvent::ToolCallUpdate {
            status,
            error_category,
            mutation_status,
            ..
        } => {
            assert_eq!(status, "failed");
            assert_eq!(error_category.as_deref(), Some("permission_denied"));
            assert_eq!(mutation_status, Some(ToolMutationStatus::NotApplied));
        }
        other => panic!("expected ToolCallUpdate, got {other:?}"),
    }
}

/// A replayed update carries the observation text as `rawOutput` and the
/// producer's facts only under `_meta.harn.data`. Reading the text alone showed
/// a restored failed command with a success glyph (bc#9208).
#[test]
fn replayed_tool_call_update_keeps_its_typed_facts_beside_the_text() {
    let raw = r#"{"jsonrpc":"2.0","method":"session/update","params":{
        "sessionId":"s1",
        "update":{"sessionUpdate":"tool_call_update",
            "toolCallId":"t1",
            "title":"wait_command",
            "status":"completed",
            "rawOutput":"Command failed (exit 1)",
            "_meta":{"harn":{"replayed":true,"data":{"command_status":"failed"}}}}}}"#;
    match decode_frame(raw) {
        RenderEvent::ToolCallUpdate { raw_output, .. } => assert_eq!(
            raw_output,
            Some(json!({
                "text": "Command failed (exit 1)",
                "data": {"command_status": "failed"},
            }))
        ),
        other => panic!("expected ToolCallUpdate, got {other:?}"),
    }
}
