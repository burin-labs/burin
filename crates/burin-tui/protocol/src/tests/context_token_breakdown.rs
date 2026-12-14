use crate::{decode_agent_event, AgentEventInfo};
use serde_json::json;

#[test]
fn decode_context_token_breakdown_typed_checkpoint() {
    let checkpoint = json!({
        "schema": "harn.llm.context_token_breakdown.v1",
        "provider": "openai",
        "model": "gpt-4o-mini",
        "call_id": "call-1",
        "iteration": 2,
        "tool_format": "json",
        "input_tokens": 128,
        "output_budget_tokens": 64,
        "context_tokens": 192,
        "message_count": 3,
        "native_tool_count": 1,
        "provider_tool_count": 0,
        "segments": [
            {"id": "system_prompt", "label": "System prompt", "tokens": 48}
        ]
    });
    let params = json!({
        "sessionId": "s1",
        "kind": "typed_checkpoint",
        "checkpoint": checkpoint
    });
    let Some(AgentEventInfo::ContextTokenBreakdown { breakdown }) = decode_agent_event(&params)
    else {
        panic!("valid context checkpoint should decode to its typed event")
    };
    assert_eq!(breakdown.provider, "openai");
    assert_eq!(breakdown.context_tokens, 192);
    assert_eq!(breakdown.segments[0].id, "system_prompt");
}

#[test]
fn malformed_context_token_breakdown_is_not_exposed_as_valid_state() {
    let params = json!({
        "kind": "typed_checkpoint",
        "checkpoint": {
            "schema": "harn.llm.context_token_breakdown.v1",
            "context_tokens": -1,
            "segments": []
        }
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::Other {
            kind: "typed_checkpoint".to_string(),
        })
    );
}
