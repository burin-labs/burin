//! Native presentation of an assistant coordinator's existing lifecycle facts.

use std::sync::Arc;

use burin_tui_session_core::{BudgetCeiling, BudgetCeilingFacts};
use burin_tui_util::{
    notification_config::{self, NotificationEvent},
    notification_delivery::{NotificationMessage, NotificationSurface, Notifier},
};

use super::{AgentTurn, ControlSocketSpec, PromptResponseError, SessionCloseOutcome};
use crate::terminal_outcome::{envelope_completed, terminal_completed_naturally, terminal_kind};
use burin_tui_host::{BurinHostResponder, QuestionObserver};
use burin_tui_protocol::HarnAgentTerminalKind;

pub(super) struct CoordinatorNotifications {
    project: String,
    notifier: Notifier,
}

impl CoordinatorNotifications {
    pub(super) fn install(
        responder: &BurinHostResponder,
        control: Option<&ControlSocketSpec>,
        project_root: &str,
    ) -> Arc<Self> {
        let presentation = Self::new(project_root);
        let question_presentation = presentation.clone();
        responder.set_question_observer(Some(QuestionObserver(Arc::new(move |question| {
            question_presentation.question(question);
        }))));
        if let Some(control) = control {
            let approval_presentation = presentation.clone();
            control
                .asks
                .set_pending_observer(Some(Arc::new(move |tool| {
                    approval_presentation.approval(tool);
                })));
        }
        presentation
    }

    fn new(project_root: &str) -> Arc<Self> {
        Arc::new(Self {
            project: std::path::Path::new(project_root)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            notifier: Notifier::for_surface(NotificationSurface::Coordinator, cfg!(test)),
        })
    }

    pub(super) fn question(&self, question: &str) {
        self.deliver(
            NotificationEvent::NeedsInput,
            0,
            &format!("{}: a question for you: {question}", self.project),
        );
    }

    pub(super) fn approval(&self, tool: &str) {
        self.deliver(
            NotificationEvent::NeedsInput,
            0,
            &format!("{}: your approval is needed for {tool}", self.project),
        );
    }

    pub(super) fn finish(
        &self,
        responder: &BurinHostResponder,
        control: Option<&ControlSocketSpec>,
        result: &anyhow::Result<AgentTurn>,
        spend_ceiling_usd: Option<f64>,
    ) {
        responder.set_question_observer(None);
        if let Some(control) = control {
            control.asks.set_pending_observer(None);
        }
        let turn = match result {
            Ok(turn) => Some(turn),
            Err(error) => error
                .downcast_ref::<PromptResponseError>()
                .and_then(|error| error.partial_turn.as_deref()),
        };
        let (event, detail) = notification_message(result, spend_ceiling_usd);
        self.deliver(
            event,
            turn.map_or(0, |turn| turn.wall_clock_ms / 1000),
            &format!("{}: {detail}", self.project),
        );
        let report = self.notifier.finish_delivery();
        if report.pending > 0 || report.unavailable > 0 {
            eprintln!("burin: notification delivery: attempted={}, completed={}, pending={}, unavailable={}",
                report.attempted, report.completed, report.pending, report.unavailable);
        }
    }

    fn deliver(&self, event: NotificationEvent, elapsed_secs: u64, body: &str) {
        // A headless coordinator owns no focused interactive view. Terminal
        // output still requires an attached tty at the shared delivery leaf.
        self.notifier.maybe_notify_message(
            &notification_config::load(),
            event,
            false,
            elapsed_secs,
            &NotificationMessage {
                title: "Burin Code".to_string(),
                body: body.to_string(),
            },
        );
    }
}

fn notification_message(
    result: &anyhow::Result<AgentTurn>,
    spend_ceiling_usd: Option<f64>,
) -> (NotificationEvent, &'static str) {
    match result {
        Ok(turn) => terminal_message(Some(turn), spend_ceiling_usd),
        Err(_) => (
            NotificationEvent::Failed,
            "assistant session stopped. Review the remaining work",
        ),
    }
}

fn terminal_message(
    turn: Option<&AgentTurn>,
    spend_ceiling_usd: Option<f64>,
) -> (NotificationEvent, &'static str) {
    let Some(turn) = turn else {
        return (
            NotificationEvent::Failed,
            "assistant session stopped. Review the remaining work",
        );
    };
    if matches!(turn.session_close, SessionCloseOutcome::Failed { .. }) {
        return (
            NotificationEvent::Failed,
            "assistant session ended, but commands may still be running. Check the session",
        );
    }
    if envelope_completed(turn.completed, turn.completion_receipt.as_ref()) {
        return (
            NotificationEvent::TurnComplete,
            "assistant session finished",
        );
    }
    if let Some(budget) = &turn.budget_exhausted {
        let facts = BudgetCeilingFacts {
            kind: budget.kind.clone(),
            ..Default::default()
        };
        let measured_legacy_spend = budget.kind.as_deref() == Some("budget_exhausted")
            && terminal_kind(turn.terminal_outcome.as_ref())
                == Some(HarnAgentTerminalKind::PolicyBudget)
            && budget
                .session_cost_usd
                .or(budget.cost_usd)
                .zip(spend_ceiling_usd)
                .is_some_and(|(spent, ceiling)| {
                    spent.is_finite()
                        && ceiling.is_finite()
                        && spent >= 0.0
                        && ceiling >= 0.0
                        && spent >= ceiling
                });
        if !terminal_completed_naturally(turn.terminal_outcome.as_ref())
            && (facts.ceiling() == BudgetCeiling::Spend || measured_legacy_spend)
        {
            return (
                NotificationEvent::Failed,
                "spend limit reached. Review the remaining work",
            );
        }
    }
    (
        NotificationEvent::Failed,
        "assistant session stopped. Review the remaining goals",
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_returned_shutdown_failure_cannot_be_presented_as_a_finished_session() {
        let completed = super::super::runtime::combine_shutdown_result(
            Ok(AgentTurn {
                completed: true,
                ..Default::default()
            }),
            Ok(()),
        );
        assert!(completed.is_ok());
        assert_eq!(
            notification_message(&completed, None).0,
            NotificationEvent::TurnComplete
        );
        let outcome = super::super::runtime::combine_shutdown_result(
            Ok(AgentTurn {
                completed: true,
                ..Default::default()
            }),
            Err(anyhow::anyhow!("fixture shutdown failed")),
        );
        assert!(outcome.is_err());
        assert_eq!(
            notification_message(&outcome, None),
            (
                NotificationEvent::Failed,
                "assistant session stopped. Review the remaining work"
            )
        );
        let partial = Err(PromptResponseError::with_partial_turn(
            -1,
            "fixture prompt failed",
            None,
            AgentTurn {
                completed: true,
                ..Default::default()
            },
        )
        .into());
        assert_eq!(
            notification_message(&partial, None).0,
            NotificationEvent::Failed
        );
    }

    #[test]
    fn presentation_keeps_the_existing_completion_and_budget_decisions() {
        let mut turn = AgentTurn {
            completed: true,
            ..Default::default()
        };
        assert_eq!(
            terminal_message(Some(&turn), None).0,
            NotificationEvent::TurnComplete
        );
        turn.budget_exhausted = Some(super::super::BudgetExhaustedStatus {
            kind: Some("llm_cost_usd".to_string()),
            ..Default::default()
        });
        assert_eq!(
            terminal_message(Some(&turn), None).0,
            NotificationEvent::TurnComplete,
            "a late budget event cannot override completed work"
        );
        turn.completed = false;
        assert!(terminal_message(Some(&turn), None)
            .1
            .starts_with("spend limit reached"));
        turn.terminal_outcome = Some(json!({"kind": "natural"}));
        assert!(!terminal_message(Some(&turn), None)
            .1
            .starts_with("spend limit reached"));
        turn.terminal_outcome = None;
        turn.budget_exhausted = None;
        turn.completed = true;
        turn.completion_receipt = Some(json!({"stop_decision": {"accepted": false}}));
        assert_eq!(
            terminal_message(Some(&turn), None).0,
            NotificationEvent::Failed
        );
        assert_eq!(terminal_message(None, None).0, NotificationEvent::Failed);
        turn.completion_receipt = None;
        turn.session_close = SessionCloseOutcome::Failed {
            reason: "fixture refused".to_string(),
        };
        assert!(terminal_message(Some(&turn), None)
            .1
            .contains("commands may still be running"));
    }

    #[test]
    fn a_legacy_budget_carrier_needs_measured_spend_and_the_actual_armed_ceiling() {
        let mut turn = AgentTurn {
            terminal_outcome: Some(json!({"kind": "policy_budget"})),
            budget_exhausted: Some(super::super::BudgetExhaustedStatus {
                kind: Some("budget_exhausted".to_string()),
                session_cost_usd: Some(1.0),
                ..Default::default()
            }),
            ..Default::default()
        };
        assert!(terminal_message(Some(&turn), Some(0.01))
            .1
            .starts_with("spend limit reached"));
        for ceiling in [None, Some(2.0), Some(f64::NAN)] {
            assert!(!terminal_message(Some(&turn), ceiling)
                .1
                .starts_with("spend limit reached"));
        }
        turn.budget_exhausted.as_mut().unwrap().session_cost_usd = None;
        assert!(!terminal_message(Some(&turn), Some(0.01))
            .1
            .starts_with("spend limit reached"));
        turn.budget_exhausted.as_mut().unwrap().session_cost_usd = Some(1.0);
        turn.terminal_outcome = None;
        assert!(!terminal_message(Some(&turn), Some(0.01))
            .1
            .starts_with("spend limit reached"));
        turn.terminal_outcome = Some(json!({"kind": "natural"}));
        assert!(!terminal_message(Some(&turn), Some(0.01))
            .1
            .starts_with("spend limit reached"));
    }
}
