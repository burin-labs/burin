use super::*;

#[test]
fn undelivered_or_empty_parse_feedback_never_claims_a_correction() {
    for payload in [
        json!({"feedbackKind": "parse_guidance", "content": "repair", "delivered": false}),
        json!({"feedbackKind": "parse_guidance", "content": "  "}),
        json!({"feedbackKind": "parse_guidance"}),
        json!({"feedbackKind": "pace_check", "content": "recalibrating"}),
    ] {
        let mut app = App::new();
        apply_render_event(&mut app, &agent_event("feedback_injected", payload));
        assert!(!app
            .timeline
            .iter()
            .any(|item| matches!(item.kind, burin_tui_state::TimelineKind::Advisory(_))));
    }
}
