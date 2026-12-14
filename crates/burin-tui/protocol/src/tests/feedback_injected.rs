//! `feedback_injected` agent-event decoding.
//!
//! Split out of `tests/mod.rs`, matching the per-topic convention already used
//! by `budget_exhausted` and `review_activity`.

use super::*;

/// The shape the pinned engine actually sends. Harn's ACP adapter builds
/// `{"feedbackKind": kind, "content": content}` in
/// `harn-serve/src/adapters/acp/events/orchestration_events.rs`, and Harn's own
/// adapter test asserts `params["feedbackKind"]`. Pinning the producer spelling
/// is the point: the tests below only covered `injection_kind`, which no engine
/// emits, so they stayed green while the pace HUD mirror was dead in production.
#[test]
fn decode_feedback_injected_reads_the_engine_feedback_kind_spelling() {
    let params = json!({
        "sessionId": "s1",
        "kind": "feedback_injected",
        "feedbackKind": "pace_check",
        "content": "recalibrating pace"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::FeedbackInjected {
            kind: Some("pace_check".to_string()),
            stop_reason: None,
            content: Some("recalibrating pace".to_string()),
            delivered: None,
        })
    );
}

/// A loop-policy cutoff must survive on the producer spelling too. The pace
/// chip selects its `Cut` phase from `kind` alone here, because the engine does
/// not send `stop_reason` on this event at all.
#[test]
fn decode_feedback_injected_reads_a_cutoff_on_the_engine_spelling() {
    let params = json!({
        "sessionId": "s1",
        "kind": "feedback_injected",
        "feedbackKind": "pace_cutoff"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::FeedbackInjected {
            kind: Some("pace_cutoff".to_string()),
            stop_reason: None,
            content: None,
            delivered: None,
        })
    );
}

#[test]
fn decode_feedback_injected_reads_pace_check_kind() {
    let params = json!({
        "sessionId": "s1",
        "injection_kind": "pace_check",
        "kind": "feedback_injected"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::FeedbackInjected {
            kind: Some("pace_check".to_string()),
            stop_reason: None,
            content: None,
            delivered: None,
        })
    );
}

#[test]
fn decode_feedback_injected_reads_pace_cutoff_stop_reason() {
    let params = json!({
        "sessionId": "s1",
        "kind": "feedback_injected",
        "injection_kind": "pace_cutoff",
        "stop_reason": "pace_cutoff"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::FeedbackInjected {
            kind: Some("pace_cutoff".to_string()),
            stop_reason: Some("pace_cutoff".to_string()),
            content: None,
            delivered: None,
        })
    );
}

/// bc#6699: the decoder carries whatever stop reason the loop emitted, losslessly.
/// A convergence policy's own name must arrive intact rather than being folded
/// into the pace cut rule's, which is what the client's routing now keys on.
#[test]
fn decode_feedback_injected_carries_a_no_progress_cutoff_verbatim() {
    let params = json!({
        "sessionId": "s1",
        "kind": "feedback_injected",
        "injection_kind": "pace_cutoff",
        "stop_reason": "no_progress_cutoff"
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::FeedbackInjected {
            kind: Some("pace_cutoff".to_string()),
            stop_reason: Some("no_progress_cutoff".to_string()),
            content: None,
            delivered: None,
        })
    );
}
