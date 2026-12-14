use super::*;

#[test]
fn provider_usage_requires_a_measured_physical_call_and_cost_fields() {
    let mut params = json!({
        "kind": "provider_usage",
        "run_usage": {
            "run_id": "run-1",
            "parent_session_id": "",
            "lineage_known": true,
            "provider_call_count": 1,
            "input_tokens": 1,
            "output_tokens": 1,
            "cache_read_tokens": 0,
            "cache_write_tokens": 0,
            "cost_usd": null,
            "known_cost_usd": 0.0,
            "unpriced_calls": 1,
            "usage_unknown_calls": 1
        }
    });
    let Some(AgentEventInfo::ProviderUsage { run_usage, .. }) = decode_agent_event(&params) else {
        panic!("provider usage must decode");
    };
    assert_eq!(run_usage.usage_unknown_calls, Some(1));
    let mut without_usage_certainty = params.clone();
    without_usage_certainty["run_usage"]
        .as_object_mut()
        .unwrap()
        .remove("usage_unknown_calls");
    assert_eq!(decode_agent_event(&without_usage_certainty), None);
    params["run_usage"]["provider_call_count"] = json!(0);
    assert_eq!(decode_agent_event(&params), None);
    params["run_usage"]["provider_call_count"] = json!(1);
    params["run_usage"]
        .as_object_mut()
        .unwrap()
        .remove("known_cost_usd");
    assert_eq!(decode_agent_event(&params), None);
}
