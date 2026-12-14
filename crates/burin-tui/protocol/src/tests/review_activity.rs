//! bc#6934: decoding Harn's end-of-turn review — the reserved terminal
//! verifier and the completion judge — into one typed `ReviewActivity`.
//!
//! The window costs real wall clock while producing no tool row and no
//! streamed text, so a client with no typed projection for it shows a bare
//! spinner for the whole thing.

use super::*;

#[test]
fn decodes_the_verifier_window_from_its_phase_not_a_payload_kind() {
    // The emitter overwrites a payload `kind` with the event name on the way
    // out, so `phase` is the only discriminator that survives to a client.
    // This fixture carries the colliding `kind` deliberately: a decode that
    // reads it would pick up "reserved_terminal_verify" and get nothing.
    let started = json!({
        "sessionId": "s1",
        "kind": "reserved_terminal_verify",
        "phase": "verify_started",
        "iteration": 4
    });
    assert_eq!(
        decode_agent_event(&started),
        Some(AgentEventInfo::ReviewActivity {
            stage: ReviewStage::Verifier,
            phase: ReviewPhase::Started,
            detail: None,
        })
    );

    let failed = json!({
        "sessionId": "s1",
        "kind": "reserved_terminal_verify",
        "phase": "verify_failed",
        "terminal_status": "completion_unverified"
    });
    assert_eq!(
        decode_agent_event(&failed),
        Some(AgentEventInfo::ReviewActivity {
            stage: ReviewStage::Verifier,
            phase: ReviewPhase::Failed,
            detail: Some("completion_unverified".to_string()),
        })
    );

    let granted = json!({
        "sessionId": "s1", "kind": "reserved_terminal_verify", "phase": "grant"
    });
    assert!(matches!(
        decode_agent_event(&granted),
        Some(AgentEventInfo::ReviewActivity {
            phase: ReviewPhase::Retrying,
            ..
        })
    ));
}

#[test]
fn an_unrecognized_verifier_phase_reports_nothing_rather_than_guessing() {
    // Falsifier for the decode's fail-closed branch. A future harn phase this
    // client predates must not be coerced into one of today's four: putting a
    // wrong progress claim on screen is the defect bc#6934 exists to fix, and
    // a `Started` guess would strand the status line open forever.
    let unknown = json!({
        "sessionId": "s1", "kind": "reserved_terminal_verify", "phase": "verify_deferred"
    });
    assert_eq!(decode_agent_event(&unknown), None);
    // A verifier event with no phase at all is equally undecidable.
    let phaseless = json!({ "sessionId": "s1", "kind": "reserved_terminal_verify" });
    assert_eq!(decode_agent_event(&phaseless), None);
}

#[test]
fn a_judge_veto_decodes_as_retrying_not_as_a_pass() {
    // `continue` means the judge rejected the finish and sent the agent back —
    // the case a user is most likely to read as the agent looping. Decoding it
    // as Passed would tell them the opposite of what happened.
    let veto = json!({
        "sessionId": "s1",
        "kind": "judge_decision",
        "verdict": "continue",
        "nextStep": "run the failing test"
    });
    assert_eq!(
        decode_agent_event(&veto),
        Some(AgentEventInfo::ReviewActivity {
            stage: ReviewStage::Judge,
            phase: ReviewPhase::Retrying,
            detail: Some("run the failing test".to_string()),
        })
    );

    let done = json!({ "sessionId": "s1", "kind": "judge_decision", "verdict": "done" });
    assert!(matches!(
        decode_agent_event(&done),
        Some(AgentEventInfo::ReviewActivity {
            stage: ReviewStage::Judge,
            phase: ReviewPhase::Passed,
            ..
        })
    ));
}

#[test]
fn a_deterministic_completion_check_is_not_a_review_window() {
    // `judge_decision` carries both the model judge and the $0 deterministic
    // stage. Only the former makes a user wait, and this surface exists to
    // explain waiting; decoding the deterministic one would put a review line
    // in scrollback for work that took no measurable time.
    let deterministic = json!({
        "sessionId": "s1",
        "kind": "judge_decision",
        "verdict": "continue",
        "source": "deterministic"
    });
    assert_eq!(decode_agent_event(&deterministic), None);

    // Same verdict, model source: this one is a real window.
    let model = json!({
        "sessionId": "s1",
        "kind": "judge_decision",
        "verdict": "continue",
        "source": "model"
    });
    assert!(matches!(
        decode_agent_event(&model),
        Some(AgentEventInfo::ReviewActivity { .. })
    ));
}
