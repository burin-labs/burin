use super::*;

#[test]
fn preserves_typed_projection() {
    let params = json!({
        "sessionId": "s1",
        "kind": "budget_exhausted",
        "maxIterations": 0,
        "budgetKind": "total_cost",
        "costUsd": 0.69,
        "limit": "total_cost",
        "limitValue": 1.25,
        "projectedCostUsd": 0.75,
        "sessionCostUsd": 0.69,
        "projectedInputTokens": 12000,
        "projectedOutputTokens": 4000,
        "maxIterations": 96,
        "wallClockMs": 1234,
        "provider": "openai",
        "model": "gpt-5.6-sol"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::BudgetExhausted(BudgetExhaustedInfo {
            kind: Some("total_cost".to_string()),
            max_iterations: Some(96),
            wall_clock_ms: Some(1234),
            cost_usd: Some(0.69),
            limit: Some("total_cost".to_string()),
            limit_value: serde_json::Number::from_f64(1.25),
            projected_cost_usd: Some(0.75),
            session_cost_usd: Some(0.69),
            projected_input_tokens: Some(12000),
            projected_output_tokens: Some(4000),
            provider: Some("openai".to_string()),
            model: Some("gpt-5.6-sol".to_string()),
        }))
    );
}
