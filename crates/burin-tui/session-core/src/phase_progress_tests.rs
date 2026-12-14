use super::*;

fn progress(state: &str, compiled: u64, replayed: bool) -> String {
    json!({
        "jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": "session-1", "update": {
            "sessionUpdate": "progress", "_meta": {"harn": {
                "phase": "module_preparation", "message": "Preparing modules",
                "replayed": replayed,
                "data": {"schema": "harn.module_preparation.v1", "state": state,
                         "modules_compiled": compiled}
            }}
        }}
    })
    .to_string()
}

#[test]
fn preparation_progress_survives_without_a_model_attempt() {
    let mut acc = TurnAccumulator::default();
    acc.apply_frame(&progress("started", 0, false), Some(10));
    acc.apply_frame(&progress("advancing", 78, false), Some(900));
    assert_eq!(acc.iteration_attempts, 0);
    assert_eq!(acc.llm_call_count, 0);
    assert_eq!(acc.phase_progress.len(), 2);
    assert_eq!(acc.phase_progress[0]["prompt_elapsed_ms"], 10);
    assert_eq!(acc.phase_progress[0]["session_id"], "session-1");
    assert_eq!(
        acc.phase_progress[1]["progress"]["data"]["modules_compiled"],
        78
    );
    assert_eq!(
        acc.phase_progress[1]["progress"]["data"]["state"],
        "advancing"
    );
    assert_eq!(acc.phase_progress_dropped, 0);
}

#[test]
fn replayed_preparation_does_not_describe_current_work() {
    let mut acc = TurnAccumulator::default();
    acc.apply_frame(&progress("advancing", 78, true), Some(20));
    assert!(acc.phase_progress.is_empty());
    assert_eq!(acc.phase_progress_dropped, 0);
}

#[test]
fn progress_overflow_retains_the_current_phase_state() {
    let mut acc = TurnAccumulator::default();
    for compiled in 0..300 {
        acc.apply_frame(&progress("advancing", compiled, false), Some(compiled));
    }
    acc.apply_frame(&progress("completed", 300, false), Some(300));
    assert_eq!(acc.phase_progress.len(), MAX_PIPELINE_LOGS_PER_TURN);
    assert_eq!(acc.phase_progress_dropped, 45);
    let latest = acc.phase_progress.last().unwrap();
    assert_eq!(latest["prompt_elapsed_ms"], 300);
    assert_eq!(latest["progress"]["data"]["state"], "completed");
    assert_eq!(latest["progress"]["data"]["modules_compiled"], 300);
}

#[test]
fn a_live_dispatch_is_retained_before_any_text_and_replay_cannot_supply_it() {
    let event = |session_id: &str, is_final: bool, replayed: bool| {
        json!({
        "jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": session_id, "update": {
            "sessionUpdate": "inference_speed", "_meta": {"harn": {
                "kind": "inference_speed", "callId": "call-1", "provider": "mock", "model": "fixture",
                "phase": if is_final { "complete" } else { "awaiting_first_token" },
                "isFinal": is_final, "elapsedMs": 0, "outputTokens": 0,
                "tokenSource": "estimated", "replayed": replayed,
            }}
        }}
    }).to_string()
    };
    let mut acc = TurnAccumulator::default();
    acc.apply_frame(&event("session-1", false, true), Some(5));
    acc.apply_frame(&event("session-1", true, false), Some(10));
    acc.apply_frame(&event("sub_agent_session_worker", false, false), Some(15));
    assert!(
        acc.first_provider_dispatch.is_none(),
        "a child cannot dispatch for its parent: {:?}",
        acc.first_provider_dispatch
    );
    assert_eq!(acc.observed_provider_requests(), None);
    acc.apply_frame(&event("session-1", false, false), Some(20));
    acc.apply_frame(&event("sub_agent_session_worker", false, false), Some(30));
    acc.apply_frame(&event("session-1", false, false), Some(40));
    assert_eq!(acc.observed_provider_requests(), Some(1));
    assert_eq!(
        ModelReach::from_provider_requests(acc.observed_provider_requests()),
        ModelReach::Reached
    );
    let dispatch = acc.first_provider_dispatch.unwrap();
    assert_eq!(dispatch["prompt_elapsed_ms"], 20);
    assert_eq!(dispatch["session_id"], "session-1");
    assert_eq!(dispatch["call"]["callId"], "call-1");
    assert!(acc.ttft_ms.is_none(), "a dispatch has not produced a token");
}
