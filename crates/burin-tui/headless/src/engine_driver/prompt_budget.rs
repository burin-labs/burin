//! The budget leg of the prompt drain.
//!
//! Extracted from `engine_driver.rs` verbatim so that file stays under the
//! Rust file-length cap. Pure move: no behavior change — the three methods
//! keep their bodies, their order, and their doc comments.

use super::{BudgetExhaustedStatus, DrainedPromptTurn};
use crate::terminal_outcome::turn_completed_naturally;

impl DrainedPromptTurn {
    /// Record the budget event without ending the turn.
    ///
    /// The event says a ceiling was hit; it does not say the turn is over, and
    /// it carries none of the facts a reader needs — which terminal was sealed,
    /// at what iteration, against what limit. Those arrive on the typed
    /// terminal and the `session/prompt` response that follow.
    pub(super) fn record_budget_exhausted(&mut self, status: BudgetExhaustedStatus) {
        self.budget_exhausted = Some(status);
    }

    /// Seal a budget stop whose terminal paperwork never arrived.
    ///
    /// The fallback, not the normal path: with the drain now waiting for the
    /// `session/prompt` response, a budget stop normally seals from its typed
    /// terminal instead. A turn cut at a ceiling did not finish, so it does not
    /// report as completed — that is what let a `max_iterations` stop read as a
    /// clean finish all the way out to the run record.
    pub(super) fn seal_budget_without_response(&mut self) {
        // A turn the agent already finished is not undone by a budget event
        // observed afterwards. Same ordering rule as every other terminal:
        // what ended the turn decides it, what followed only annotates.
        let has_final_response = self.acc.has_final_response();
        if turn_completed_naturally(
            self.acc.terminal_outcome.as_ref(),
            self.acc.terminal_sealed_after_response,
            has_final_response,
        ) {
            self.completed = true;
            self.incomplete_reason = None;
            return;
        }
        let kind = self
            .budget_exhausted
            .as_ref()
            .and_then(|status| status.kind.as_deref())
            .unwrap_or("unattributed");
        self.completed = false;
        self.incomplete_reason = Some(format!("budget_exhausted_{kind}"));
    }

    /// Seal a budget stop from the event alone, ending the turn.
    ///
    /// Used by the post-inactivity grace drain, which has already given up its
    /// window and has no response to wait for.
    pub(super) fn finish_budget_exhausted(&mut self, status: BudgetExhaustedStatus) {
        self.record_budget_exhausted(status);
        self.seal_budget_without_response();
    }
}
