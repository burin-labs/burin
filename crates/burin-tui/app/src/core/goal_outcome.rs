//! Saying whether the goal was met.
//!
//! A reply can end normally with the work undone. Harn reports the two facts
//! separately, and this is the one a person reads as "did it work".

use burin_tui_state::BURIN_GOAL_OUTCOME_CODE;
use burin_tui_util::{localization::translate, localized_format};
use serde_json::Value;

use super::App;

/// Add the result to the transcript, and to the status line when it is free.
pub(super) fn present(app: &mut App, outcome: &Value, status_line: bool) {
    let Some(text) = goal_outcome_text(outcome) else {
        return;
    };
    if status_line {
        app.set_ui_notice_coded(text, BURIN_GOAL_OUTCOME_CODE);
    } else {
        app.timeline
            .push_coded_notice(text, BURIN_GOAL_OUTCOME_CODE);
    }
}

/// `None` when nothing was there to assess, as in an ordinary question.
fn goal_outcome_text(outcome: &Value) -> Option<String> {
    let reason = outcome["reason"].as_str().unwrap_or_default();
    let count = |name: &str| outcome["requirements"][name].as_u64().unwrap_or(0);
    let (met, required) = (count("met_count"), count("required_count"));
    let text = match outcome["kind"].as_str()? {
        "achieved" => translate("Goal met.").to_string(),
        "partially_achieved" if required > 0 => localized_format!(
            "Goal partly met: {met} of {required} requirements.",
            met = met,
            required = required
        ),
        "partially_achieved" => translate("Goal partly met.").to_string(),
        "not_achieved" if required > 0 => localized_format!(
            "Goal not met: {met} of {required} requirements.",
            met = met,
            required = required
        ),
        "not_achieved" => translate("Goal not met.").to_string(),
        "unknown" if !matches!(reason, "" | "unassessed" | "no_declared_requirements") => {
            translate("Burin could not tell whether the goal was met.").to_string()
        }
        _ => return None,
    };
    Some(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_engine::RenderEvent;
    use burin_tui_state::{NoticeLevel, TimelineKind, TranscriptDensity};
    use serde_json::json;

    /// The reply ends normally in every row; only Harn's assessment differs.
    #[test]
    fn a_normal_ending_still_says_whether_the_goal_was_met() {
        let counts = json!({ "required_count": 3, "met_count": 1 });
        for (kind, reason, requirements, expected) in [
            ("achieved", "goal_assessed", Value::Null, Some("Goal met.")),
            (
                "partially_achieved",
                "requirements_unmet",
                counts.clone(),
                Some("Goal partly met: 1 of 3 requirements."),
            ),
            (
                "not_achieved",
                "completion_not_accepted",
                Value::Null,
                Some("Goal not met."),
            ),
            (
                "unknown",
                "pending_effects",
                counts,
                Some("Burin could not tell whether the goal was met."),
            ),
            ("unknown", "unassessed", Value::Null, None),
            ("unknown", "no_declared_requirements", Value::Null, None),
        ] {
            let mut app = App::new();
            app.session_id = Some("sess-1".into());
            app.runtime.mark_running(None);
            app.active_prompt_id = Some(7);
            crate::core::apply_render_event(
                &mut app,
                &RenderEvent::Response {
                    id: json!(7),
                    result: json!({
                        "stopReason": "end_turn",
                        "_meta": { "harn": {
                            "terminal": { "kind": "natural", "owner": "agent", "reason": "end_turn" },
                            "goal_outcome": {
                                "kind": kind, "reason": reason, "evidence_id": null,
                                "requirements": requirements,
                            },
                        } },
                    }),
                },
            );
            let shown = app
                .timeline
                .items()
                .iter()
                .find_map(|item| match &item.kind {
                    TimelineKind::Notice(notice)
                        if notice.code.as_deref() == Some(BURIN_GOAL_OUTCOME_CODE) =>
                    {
                        assert_eq!(notice.level, NoticeLevel::Info);
                        assert!(burin_tui_state::notice_visible_at(
                            notice,
                            TranscriptDensity::Minimal
                        ));
                        Some(notice.text.clone())
                    }
                    _ => None,
                });
            assert_eq!(shown.as_deref(), expected, "{kind}/{reason}");
        }
    }
}
