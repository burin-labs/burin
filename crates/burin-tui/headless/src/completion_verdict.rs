//! The one reading of the completion gate's verdict.
//!
//! The pipeline's completion gate writes a receipt at its decision
//! (`runtime.set_completion_receipt`). Every surface that tells a person whether
//! a turn's work was checked reads it through [`completion_from_receipt`]: the
//! headless terminal record and the interactive turn summary. Two readers that
//! each derived the verdict their own way is how one turn reported both
//! "verified" and "not verified" (bc#9351).

use burin_tui_protocol::HarnAgentTerminalKind;
use serde_json::Value;

use crate::terminal_outcome::terminal_kind;

/// What the run ACHIEVED, kept strictly apart from why the loop stopped.
///
/// These are two independent questions and one field used to answer both. A run
/// can finish the work and still be stopped by a governor, and a run can be cut
/// off having finished nothing. Collapsing them is how a completed task was
/// recorded as a failure whose stated cause was "the done-judge cap was
/// reached" — a fact about the harness, offered as a verdict on the work
/// (bc#8492).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Completion {
    /// The work was checked and is done.
    Complete,
    /// The work was checked and is not done, or no work landed.
    Incomplete,
    /// Nothing checked. A positive claim that no verdict exists, NOT a missing
    /// value: spelled the way the protocol terminal kind and the envelope's
    /// incomplete reason already spell it, so a reader meets one word.
    Unverified,
}

impl Completion {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Complete => "complete",
            Self::Incomplete => "incomplete",
            Self::Unverified => "unverified",
        }
    }
}

/// The completion gate's verdict, as read from its receipt.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ReceiptCompletion {
    pub stop_decision_reported: bool,
    pub completion: Completion,
    /// Whether the gate refused the turn, separate from whether verification
    /// ran. An accepted conversational turn can be unverified; a refused turn
    /// must remain visible even when it wrote nothing.
    pub rejected: bool,
    /// What decided `completion`: `completion_receipt`, or `terminal_kind` when
    /// Harn's terminal overruled a stale `Complete`.
    pub source: &'static str,
    /// Whether the run changed the workspace, or `None` when the receipt did not
    /// measure it.
    pub saw_write: Option<bool>,
}

/// Read the completion gate's own verdict, when it produced one.
pub fn completion_from_receipt(receipt: &Value) -> Option<ReceiptCompletion> {
    let verdict = receipt_verdict(receipt)?;
    // `completion_unverified` is not a stop-reason judgment like `policy_stop`
    // or `policy_no_progress` — a governor ending the loop for one of those
    // does not contradict a receipt that found real, checked work (see
    // `a_governor_stop_on_verified_work_exits_zero`). `completion_unverified`
    // is different: it is Harn's own terminal saying the completion gate never
    // reached a verdict at all. A receipt that nonetheless reports `Complete`
    // there is answering a stale or unrelated question (bc#9469: a declared
    // verifier that had passed earlier, read after the judge cap sealed
    // `completion_unverified`) rather than rebutting the terminal. Two owners
    // answered "is this done"; the terminal, not the receipt, decided the turn.
    if verdict.completion == Completion::Complete
        && terminal_kind(receipt.get("terminal"))
            == Some(HarnAgentTerminalKind::CompletionUnverified)
    {
        return Some(ReceiptCompletion {
            completion: Completion::Unverified,
            source: "terminal_kind",
            ..verdict
        });
    }
    Some(verdict)
}

fn receipt_verdict(receipt: &Value) -> Option<ReceiptCompletion> {
    let session = receipt.get("product_session")?.as_object()?;
    let saw_write = session.get("saw_write").and_then(Value::as_bool);
    let gate_passed = receipt.get("gate_passed").and_then(Value::as_bool)?;
    let gate_reason = receipt
        .get("gate_reason")
        .and_then(Value::as_str)
        .map(str::trim);
    let accepted = receipt
        .pointer("/stop_decision/accepted")
        .and_then(Value::as_bool);
    let rejected = accepted == Some(false);
    let verdict = |completion| ReceiptCompletion {
        stop_decision_reported: accepted.is_some(),
        completion,
        rejected,
        source: "completion_receipt",
        saw_write,
    };
    // `any_verification_ran` is the discriminator that makes this record worth
    // writing: without it a false verdict says one thing about a verifier that
    // ran and went red and a verifier that never executed at all.
    let any_verification_ran = session
        .get("any_verification_ran")
        .and_then(Value::as_bool)?;
    // A gate may accept a read-only or conversational task without invoking a
    // verifier. That is a valid gate decision, but it is not a checked verdict:
    // the terminal record must keep absence distinct from verified completion.
    if !any_verification_ran {
        return Some(verdict(Completion::Unverified));
    }
    if gate_passed {
        return Some(verdict(Completion::Complete));
    }
    // A false boolean cannot distinguish "checked and wrong" from "no usable
    // verdict". The gate's own reason can: these are absence-of-evidence
    // outcomes, not adverse verification results. This is the exact #8492
    // shape (`any_verification_ran=true`, `gate_reason=missing_verification`),
    // where some verification occurred but none established completion after
    // the final work. Keep that third state instead of charging it as failure.
    //
    // `verifier_unavailable` is a declared verifier whose program is missing on
    // this host, so it never ran (bc#9348). `required_checks_unmeasured` is a
    // repository commit check that timed out or could not start (bc#9547).
    // `required_checks_failed` is deliberately absent: a hook that ran and
    // refused is a checked, adverse verdict.
    let verdict_is_missing = matches!(
        gate_reason,
        Some(
            "missing_verification"
                | "declared_verifier_missing"
                | "verifier_green_before_any_write"
                | "verifier_unavailable"
                | "required_checks_unmeasured"
        )
    );
    if verdict_is_missing {
        return Some(verdict(Completion::Unverified));
    }
    Some(verdict(Completion::Incomplete))
}

#[cfg(test)]
mod shared_table_tests {
    use super::*;

    /// Every case in the cross-surface table reads here the way the table
    /// says; the IDE's Swift reader runs the same table.
    #[test]
    fn every_surface_reads_the_receipt_the_way_the_shared_table_says() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../spec/completion-receipt-verdicts.json");
        let table: Value =
            serde_json::from_slice(&std::fs::read(&path).expect("read the receipt verdict table"))
                .expect("decode the receipt verdict table");
        let cases = table["cases"].as_array().expect("cases");
        assert!(!cases.is_empty(), "the table must not be empty");
        for case in cases {
            let name = case["name"].as_str().expect("case name");
            let verdict = completion_from_receipt(&case["receipt"]);
            assert_eq!(
                verdict.map(|verdict| verdict.completion.as_str()),
                case["completion"].as_str(),
                "{name}"
            );
            assert_eq!(
                verdict.map(|verdict| verdict.saw_write.unwrap_or(false)),
                case["work_landed"].as_bool(),
                "{name}"
            );
            assert_eq!(
                verdict.map(|verdict| verdict.rejected),
                case["rejected"].as_bool(),
                "{name}"
            );
            assert_eq!(
                verdict.map(|verdict| verdict.stop_decision_reported),
                case["stop_reported"].as_bool(),
                "{name}"
            );
        }
    }
}
