use serde_json::Value;

use crate::completion_verdict::{completion_from_receipt, Completion};

use burin_tui_session_core::{terminal_decides_turn, TerminalStop};

use burin_tui_protocol::HarnAgentTerminalKind;

/// The typed terminal kind carried by a Harn terminal checkpoint.
///
/// `None` means there is no terminal, or it carries no `kind` string at all —
/// which is a different fact from a terminal whose kind this binding does not
/// name. The open enum keeps those two apart: a kind a newer Harn introduces
/// arrives as [`HarnAgentTerminalKind::Unrecognized`] carrying the wire string
/// verbatim, rather than being folded into a neighbouring variant or collapsing
/// into the same `false` a missing terminal produces.
pub(crate) fn terminal_kind(terminal: Option<&Value>) -> Option<HarnAgentTerminalKind> {
    terminal
        .and_then(|value| value.get("kind"))
        .and_then(Value::as_str)
        .map(HarnAgentTerminalKind::from_wire)
}

/// Whether Harn's typed terminal checkpoint says the agent reached its natural
/// terminal. This is stronger evidence than a lifecycle event such as a budget
/// ceiling, which may be observed after the agent has already finished.
pub(crate) fn terminal_completed_naturally(terminal: Option<&Value>) -> bool {
    matches!(
        terminal_kind(terminal),
        Some(HarnAgentTerminalKind::Natural)
    )
}

/// Decode the typed kind before applying the shared prompt-terminal contract.
/// The exhaustive policy belongs to `burin_tui_session_core`.
fn terminal_decides(
    terminal: Option<&Value>,
    sealed_after_response: bool,
    has_final_response: bool,
) -> bool {
    terminal_decides_turn(
        terminal_kind(terminal),
        sealed_after_response,
        has_final_response,
    )
}

/// Whether this turn completed, reading the terminal's kind and its ordering.
///
/// A natural terminal completes the turn outright. A terminal whose kind decides
/// on its own never completes it, whenever it was sealed. Everything else — the
/// incidental provider and runtime faults — completes the turn only when it
/// arrived after the agent had already delivered a final response, in which case
/// it annotates instead of deciding (see [`late_terminal_annotation`]).
pub(crate) fn turn_completed_naturally(
    terminal: Option<&Value>,
    sealed_after_response: bool,
    has_final_response: bool,
) -> bool {
    if terminal_completed_naturally(terminal) {
        return true;
    }
    terminal.is_some() && !terminal_decides(terminal, sealed_after_response, has_final_response)
}

/// The run ended by itself over a check that is still red.
pub(crate) const CHECK_FAILED: &str = "check_failed";

/// Why a run that ended by itself is not done, shared by the turn, envelope and exit verdict.
/// A stop the gate accepted over a red check stands, but a script must not read it as a success.
pub(crate) fn completion_veto_reason(receipt: Option<&Value>) -> Option<&'static str> {
    let receipt = receipt?;
    let Some(verdict) = completion_from_receipt(receipt) else {
        return Some("completion_decision_unreported");
    };
    if !verdict.stop_decision_reported {
        return Some("completion_decision_unreported");
    }
    if verdict.rejected {
        return Some("product_completion_gate_failed");
    }
    (verdict.completion == Completion::Incomplete).then_some(CHECK_FAILED)
}

pub(crate) fn envelope_completed(turn_completed: bool, receipt: Option<&Value>) -> bool {
    if !turn_completed {
        return false;
    }
    completion_veto_reason(receipt).is_none()
}

/// Return the honest incomplete reason for a non-natural Harn terminal.
///
/// Kept for callers that hold no ordering fact; prefer [`turn_incomplete_reason`],
/// which can tell a deciding terminal from one that merely followed the turn.
///
/// The kind names the owner, not the cause. Harn already resolved the cause and
/// put it on the same checkpoint, and [`TerminalStop`] is the one reader of it,
/// shared with the interactive surface. Reading `kind` alone rendered a missing
/// Ollama model, an empty-completion retry exhaustion, and a context overflow as
/// one indistinguishable `agent_terminal_provider_error`, and the operator had
/// to go read `events.sqlite` by hand to tell them apart (#6395).
pub(crate) fn terminal_incomplete_reason(terminal: Option<&Value>) -> Option<String> {
    Some(TerminalStop::from_checkpoint(terminal?)?.machine_reason())
}

/// The incomplete reason for a settled turn, or `None` when nothing ended it early.
pub(crate) fn turn_incomplete_reason(
    terminal: Option<&Value>,
    sealed_after_response: bool,
    has_final_response: bool,
) -> Option<String> {
    if !terminal_decides(terminal, sealed_after_response, has_final_response) {
        return None;
    }
    terminal_incomplete_reason(terminal)
}

/// The non-natural terminal that was observed but did not decide the turn.
///
/// Recorded rather than discarded: a late `provider_error` is real, worth
/// surfacing in the receipt, and a reader who sees a completed turn beside one
/// can go and look. `None` when the terminal decided the turn, or when there is
/// nothing to annotate.
pub(crate) fn late_terminal_annotation(
    terminal: Option<&Value>,
    sealed_after_response: bool,
    has_final_response: bool,
) -> Option<String> {
    if terminal_decides(terminal, sealed_after_response, has_final_response) {
        return None;
    }
    terminal_incomplete_reason(terminal)
}

#[cfg(test)]
mod tests {
    use serde_json::{json, Value};

    use burin_tui_protocol::HarnAgentTerminalKind;

    use super::{
        completion_veto_reason, envelope_completed, late_terminal_annotation,
        terminal_completed_naturally, terminal_incomplete_reason, terminal_kind,
        turn_completed_naturally, turn_incomplete_reason,
    };

    /// The falsifier for #7782. A terminal kind outside the vocabulary this
    /// binding was generated from must arrive as `Unrecognized`, carrying the
    /// wire string verbatim.
    ///
    /// The failure this guards against is silent, which is why it is asserted on
    /// the typed value rather than on any boolean downstream of it. A closed
    /// decode folds an unknown kind into a neighbouring variant — `Unknown` is
    /// the obvious neighbour, and it is a kind Harn really emits — so the
    /// reader cannot tell a kind Harn added from one Harn deliberately called
    /// unknown, and `terminal_completed_naturally` reports the same `false` it
    /// reports for a terminal that was never emitted at all.
    #[test]
    fn a_terminal_kind_this_binding_does_not_name_arrives_as_unrecognized() {
        let future = json!({"kind": "policy_context_exhausted"});

        assert_eq!(
            terminal_kind(Some(&future)),
            Some(HarnAgentTerminalKind::Unrecognized(
                "policy_context_exhausted".to_string()
            )),
            "an unnamed kind was folded into a named variant instead of being preserved"
        );

        // It is not laundered into a completion, and it is distinguishable from
        // the absent terminal that produces the same boolean.
        assert!(!terminal_completed_naturally(Some(&future)));
        assert_eq!(terminal_kind(None), None);

        // The wire string survives into the operator-facing label, so the
        // reason a newer Harn reports is never rewritten by an older host.
        assert_eq!(
            terminal_incomplete_reason(Some(&future)).as_deref(),
            Some("agent_terminal_policy_context_exhausted")
        );
    }

    /// The negative control for the falsifier above: every kind this binding
    /// does name still decodes to its own variant and still renders the label it
    /// rendered before the migration. Table-driven over the generated
    /// vocabulary, so a kind added at the next repin joins the table for free.
    #[test]
    fn every_known_terminal_kind_maps_as_it_did_before_the_open_enum() {
        for known in HarnAgentTerminalKind::KNOWN {
            let terminal = json!({"kind": known.as_str()});

            assert_eq!(
                terminal_kind(Some(&terminal)).as_ref(),
                Some(known),
                "known kind {known} did not decode to its own variant"
            );
            assert!(
                known.is_known(),
                "{known} is in KNOWN but reports itself unrecognized"
            );
            assert_eq!(
                terminal_completed_naturally(Some(&terminal)),
                *known == HarnAgentTerminalKind::Natural,
                "natural completion changed for {known}"
            );

            let expected = (*known != HarnAgentTerminalKind::Natural)
                .then(|| format!("agent_terminal_{known}"));
            assert_eq!(
                terminal_incomplete_reason(Some(&terminal)),
                expected,
                "incomplete reason changed for {known}"
            );
        }
    }

    #[test]
    fn only_non_natural_terminals_are_incomplete() {
        assert_eq!(
            terminal_incomplete_reason(Some(&json!({"kind": "policy_stop"}))).as_deref(),
            Some("agent_terminal_policy_stop")
        );
        assert_eq!(
            terminal_incomplete_reason(Some(&json!({"kind": "natural"}))),
            None
        );
        assert_eq!(terminal_incomplete_reason(None), None);
    }

    /// The falsifier for #6395, using the three real failures from that report.
    /// Before the fix all three rendered as the same bare
    /// `agent_terminal_provider_error`, and the operator could only tell them
    /// apart by querying `events.sqlite`. Each must now name its own cause.
    #[test]
    fn a_provider_failure_names_its_cause_and_not_only_its_class() {
        let missing_model = json!({
            "kind": "provider_error",
            "terminalClass": "provider_misconfigured",
            "message": "ollama HTTP 404 Not Found [model_unavailable]: model 'gemma4:12b-mxfp8' not found",
        });
        let reason = terminal_incomplete_reason(Some(&missing_model)).expect("a reason");
        assert!(
            reason.contains("gemma4:12b-mxfp8"),
            "the model id the operator has to fix is missing: {reason}"
        );
        assert_eq!(
            reason,
            "agent_terminal_provider_error [provider_misconfigured]: \
             ollama HTTP 404 Not Found [model_unavailable]: model 'gemma4:12b-mxfp8' not found"
        );

        let overflow = json!({
            "kind": "provider_error",
            "terminalClass": "context_overflow",
            "message": "llamacpp HTTP 400 Bad Request [context_overflow]: request (17014 tokens) exceeds the available context size (16384 tokens)",
        });
        let overflow_reason = terminal_incomplete_reason(Some(&overflow)).expect("a reason");
        assert!(
            overflow_reason.contains("16384"),
            "the context size to raise is missing: {overflow_reason}"
        );

        // The discriminating property: two failures of the same KIND no longer
        // render identically. This is the whole complaint in one assertion.
        assert_ne!(reason, overflow_reason);
    }

    /// Detail is carried when the provider supplies text distinct from the
    /// message, and the class is optional — a terminal may carry neither.
    #[test]
    fn detail_is_carried_and_a_classless_terminal_still_reads_cleanly() {
        assert_eq!(
            terminal_incomplete_reason(Some(&json!({
                "kind": "provider_error",
                "message": "exhausted empty-completion retry budget",
                "detail": "attempt_count=2",
            })))
            .as_deref(),
            Some("agent_terminal_provider_error: exhausted empty-completion retry budget (attempt_count=2)")
        );
    }

    /// The negative control. Absent, non-string, and blank fields must leave the
    /// bare label untouched rather than producing `...[]` or a trailing colon —
    /// and every pre-existing caller that reads the plain label keeps working.
    #[test]
    fn absent_blank_and_non_string_diagnostics_leave_the_bare_label_intact() {
        for terminal in [
            json!({"kind": "provider_error"}),
            json!({"kind": "provider_error", "message": "", "terminalClass": "   "}),
            json!({"kind": "provider_error", "message": 404, "detail": {"nested": true}}),
        ] {
            assert_eq!(
                terminal_incomplete_reason(Some(&terminal)).as_deref(),
                Some("agent_terminal_provider_error"),
                "bare label changed for {terminal}"
            );
        }
    }

    #[test]
    fn natural_completion_requires_the_typed_natural_kind() {
        assert!(terminal_completed_naturally(Some(
            &json!({"kind": "natural"})
        )));
        assert!(!terminal_completed_naturally(Some(
            &json!({"kind": "policy_budget"})
        )));
        assert!(!terminal_completed_naturally(None));
    }

    // ---- the matched pair: for an incidental fault, order decides

    /// The negative control for the ordering narrowing, and the dogfood fix it
    /// must not undo. Two runs that wrote a full final report and left verified
    /// patches on disk were recorded `completed: false` because a stray call
    /// sealed a `provider_error` after they had already finished. A provider
    /// fault is suffered, not chosen, so order still governs it.
    #[test]
    fn a_terminal_sealed_after_the_final_response_annotates_and_does_not_decide() {
        let terminal = json!({"kind": "provider_error"});

        assert!(turn_completed_naturally(Some(&terminal), true, true));
        assert_eq!(turn_incomplete_reason(Some(&terminal), true, true), None);
        assert_eq!(
            late_terminal_annotation(Some(&terminal), true, true).as_deref(),
            Some("agent_terminal_provider_error"),
            "the late terminal is recorded even though it did not decide"
        );
    }

    #[test]
    fn a_terminal_sealed_before_any_response_still_decides() {
        let terminal = json!({"kind": "provider_error"});

        assert!(!turn_completed_naturally(Some(&terminal), false, false));
        assert_eq!(
            turn_incomplete_reason(Some(&terminal), false, false).as_deref(),
            Some("agent_terminal_provider_error")
        );
        assert_eq!(
            late_terminal_annotation(Some(&terminal), false, false),
            None,
            "nothing to annotate: the terminal is the only account of this turn"
        );
    }

    /// The direction control, and the reason this rule is about ORDER and not
    /// about the stop reason. Harn reports ACP `end_turn` for a policy stop as
    /// well as for a natural one, so a rule keyed on the stop reason would
    /// launder this policy stop into a completion. A terminal that arrived
    /// before the agent said anything decides, whatever the turn later reports.
    #[test]
    fn a_policy_stop_that_preceded_the_response_is_never_laundered_into_completion() {
        let terminal = json!({"kind": "policy_stop"});

        assert!(!turn_completed_naturally(Some(&terminal), false, true));
        assert_eq!(
            turn_incomplete_reason(Some(&terminal), false, true).as_deref(),
            Some("agent_terminal_policy_stop")
        );
        assert_eq!(late_terminal_annotation(Some(&terminal), false, true), None);
    }

    /// A late terminal on a turn that produced nothing is not a completion
    /// either: with no final response there is no competing account of the turn.
    #[test]
    fn a_late_flag_without_a_final_response_still_decides() {
        let terminal = json!({"kind": "runtime_error"});

        assert!(!turn_completed_naturally(Some(&terminal), true, false));
        assert_eq!(
            turn_incomplete_reason(Some(&terminal), true, false).as_deref(),
            Some("agent_terminal_runtime_error")
        );
    }

    /// THE FALSIFIER. Session 2ecff61d sealed a `policy_no_progress` terminal
    /// after the model had already written a final response, and the envelope
    /// published `completed: true`. The completion policy read that turn and
    /// ruled it had not finished; the ordering rule demoted that ruling to a
    /// footnote because the model got the last word in. A run going nowhere is
    /// exactly the run that still produces a final response, so the ordering
    /// rule cannot be allowed to govern a kind the policy chose.
    #[test]
    fn a_policy_terminal_sealed_after_the_final_response_still_decides() {
        let terminal = json!({"kind": "policy_no_progress"});

        assert!(
            !turn_completed_naturally(Some(&terminal), true, true),
            "a policy verdict was laundered into a completion by its ordering"
        );
        assert_eq!(
            turn_incomplete_reason(Some(&terminal), true, true).as_deref(),
            Some("agent_terminal_policy_no_progress"),
            "the policy's own reason must reach the reader, not be dropped"
        );
        assert_eq!(
            late_terminal_annotation(Some(&terminal), true, true),
            None,
            "a deciding terminal is the account of the turn, not a note beside it"
        );

        // And it survives the verifier veto composing on top: a run this
        // terminal decided is incomplete whether or not a verifier was declared.
        assert!(!envelope_completed(
            turn_completed_naturally(Some(&terminal), true, true),
            None
        ));
    }

    /// Every kind that decides on its own, checked at the worst ordering for the
    /// claim: sealed after a final response, which is the shape that used to
    /// read as completion. Table-driven so the list stays readable and a kind
    /// reclassified later has one place to move.
    #[test]
    fn every_chosen_terminal_kind_decides_at_the_ordering_that_used_to_hide_it() {
        for kind in [
            "policy_no_progress",
            "policy_thrash",
            "policy_guardrail",
            "policy_stop",
            "completion_unverified",
            "user_cancelled",
            "suspended",
        ] {
            let terminal = json!({ "kind": kind });
            assert!(
                !turn_completed_naturally(Some(&terminal), true, true),
                "{kind} read as completed when sealed after a final response"
            );
            assert_eq!(
                turn_incomplete_reason(Some(&terminal), true, true).as_deref(),
                Some(format!("agent_terminal_{kind}").as_str()),
                "{kind} lost its reason"
            );
        }
    }

    /// The boundary of the narrowing, held by an existing measurement. A budget
    /// ceiling is not a judgment about the work: an agent can finish on its last
    /// allowed iteration, so a `policy_budget` terminal sealed after a real
    /// final response still only annotates. Whether that run did the work is the
    /// declared verifier's question, and the envelope asks it separately.
    #[test]
    fn a_budget_ceiling_is_not_a_judgment_and_keeps_the_ordering_rule() {
        let terminal = json!({"kind": "policy_budget"});

        assert!(turn_completed_naturally(Some(&terminal), true, true));
        assert_eq!(turn_incomplete_reason(Some(&terminal), true, true), None);
        assert_eq!(
            late_terminal_annotation(Some(&terminal), true, true).as_deref(),
            Some("agent_terminal_policy_budget")
        );

        // Sealed before any response it decides, exactly as it always did.
        assert!(!turn_completed_naturally(Some(&terminal), false, false));
    }

    /// A kind outside this binding's vocabulary must not read as completion at
    /// any ordering. `Unknown` is the same case from the other direction: Harn
    /// declining to name a kind is not Harn reporting a finished turn. Absence
    /// of a classification reads as incomplete, never as success.
    #[test]
    fn an_unnamed_or_unknown_terminal_kind_never_reads_as_completed() {
        for kind in ["policy_context_exhausted", "unknown"] {
            let terminal = json!({ "kind": kind });
            assert!(
                !turn_completed_naturally(Some(&terminal), true, true),
                "{kind} read as completed when sealed after a final response"
            );
            assert!(
                !turn_completed_naturally(Some(&terminal), false, false),
                "{kind} read as completed when it was the only account of the turn"
            );
            assert!(!envelope_completed(
                turn_completed_naturally(Some(&terminal), true, true),
                None
            ));
        }
    }

    /// The remaining negative control: a terminal absent altogether is not a
    /// completion, and this change did not give one to it.
    #[test]
    fn an_absent_terminal_is_still_not_a_completion() {
        assert!(!turn_completed_naturally(None, true, true));
        assert!(!turn_completed_naturally(None, false, false));
    }

    #[test]
    fn the_envelope_projects_the_measured_stop_decision() {
        let table: Value = serde_json::from_slice(
            &std::fs::read(
                std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../../spec/completion-receipt-verdicts.json"),
            )
            .expect("read shared verdict cases"),
        )
        .expect("decode shared verdict cases");
        let cases = table["cases"].as_array().expect("cases");
        assert!(!cases.is_empty());
        for case in cases {
            let receipt = &case["receipt"];
            assert!(
                !envelope_completed(false, Some(receipt)),
                "{}",
                case["name"]
            );
            if case["stop_reported"].as_bool() == Some(true) {
                let rejected = case["rejected"].as_bool().expect("reported refusal");
                let red = case["completion"].as_str() == Some("incomplete");
                assert_eq!(
                    envelope_completed(true, Some(receipt)),
                    !rejected && !red,
                    "{}",
                    case["name"]
                );
            } else {
                assert!(!envelope_completed(true, Some(receipt)), "{}", case["name"]);
                assert_eq!(
                    completion_veto_reason(Some(receipt)),
                    Some("completion_decision_unreported"),
                    "{}",
                    case["name"]
                );
            }
        }
    }

    #[test]
    fn no_terminal_at_all_completes_nothing_and_annotates_nothing() {
        assert!(!turn_completed_naturally(None, true, true));
        assert_eq!(turn_incomplete_reason(None, true, true), None);
        assert_eq!(late_terminal_annotation(None, true, true), None);
    }
}
