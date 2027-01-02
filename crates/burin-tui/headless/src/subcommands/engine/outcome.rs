//! Verdict for a finished agent turn: did it succeed, and if not, how do we say
//! so?
//!
//! This module owns two things that must stay in lockstep:
//!
//! - the **outcome vocabulary** (`budget_exhausted`, `agent_timeout`,
//!   `agent_incomplete`, `no_response`, `tool_path_not_exercised`) that the eval
//!   runner routes on, together with the exit code each one maps to; and
//! - the **user-facing explanation** for every non-success verdict.
//!
//! Both are derived purely from a settled [`AgentTurn`] — no I/O, no env, no
//! clock — so the classifier is exhaustively testable from struct literals.
//! Keeping the verdict and its wording together is deliberate: a new outcome
//! kind cannot be added without also writing the sentence a user reads for it.

use serde_json::Value;

use burin_tui_protocol::HarnAgentTerminalOwner;
use burin_tui_session_core::{BudgetCeiling, BudgetCeilingFacts, WorkDone};
use burin_tui_util::localization::translate;
use burin_tui_util::workspace_authority::WorkspaceAuthority;

use crate::command_error::CommandError;
use crate::completion_verdict::completion_from_receipt;
pub(super) use crate::completion_verdict::Completion;
use crate::engine_driver::AgentTurn;
use crate::exit;
use crate::terminal_outcome::{completion_veto_reason, turn_completed_naturally, CHECK_FAILED};
use incomplete_message::{failed_check_sentence, host_request_summary, no_response_message};

/// Reasons that mean the engine never produced a terminal status before a
/// timeout boundary — a genuine loss of contact or over-budget turn. The bare
/// `inactivity_timeout` covers post-timeout drains that are ever bypassed.
fn is_timeout_no_response(incomplete_reason: Option<&str>) -> bool {
    matches!(
        incomplete_reason.map(|reason| reason.strip_prefix("agent_terminal_").unwrap_or(reason)),
        Some("inactivity_timeout")
            | Some("inactivity_timeout_no_response")
            | Some("wall_clock_timeout")
    )
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct AgentTurnOutcome {
    stop_refused: bool,
    pub(super) error: Option<String>,
    pub(super) kind: Option<&'static str>,
    pub(super) budget_exhausted: Option<Value>,
    /// Completion and stop reason, separated. Carried here rather than derived
    /// again at each reader so the record, the envelope and the exit code
    /// cannot disagree about the same run.
    pub(super) terminal: TerminalRecord,
}

/// The command's end state, projected from the existing completion and stop owners.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum AgentTurnEndReason {
    Completed,
    CompletedThenCut,
    Incomplete,
    Unverified,
}

impl AgentTurnEndReason {
    fn as_str(self) -> &'static str {
        match self {
            Self::Completed => "completed",
            Self::CompletedThenCut => "completed_then_cut",
            Self::Incomplete => "incomplete",
            Self::Unverified => "unverified",
        }
    }
}

impl AgentTurnOutcome {
    fn end_reason(&self) -> AgentTurnEndReason {
        if agent_turn_command_succeeds(self) {
            if self.terminal.completion == Completion::Complete
                && self.terminal.stop_owner == StopOwner::Governor
            {
                AgentTurnEndReason::CompletedThenCut
            } else {
                AgentTurnEndReason::Completed
            }
        } else if self.terminal.completion == Completion::Unverified {
            AgentTurnEndReason::Unverified
        } else {
            AgentTurnEndReason::Incomplete
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct AgentTurnOutcomeRequirements {
    pub(super) require_tool_call_events: bool,
    /// Workspace trust held this run read-only (no `--trust-workspace`, no
    /// ledger grant). A policy stop is then reported as the trust gate with
    /// the flag that lifts it, instead of as a permission-policy denial the
    /// operator cannot find in their policy (#7868).
    pub(super) untrusted_workspace: bool,
    /// Whether this workspace is the operator's project or data the run may
    /// read but must not execute or mutate.
    pub(super) workspace_authority: WorkspaceAuthority,
}

impl Default for AgentTurnOutcomeRequirements {
    fn default() -> Self {
        Self {
            require_tool_call_events: false,
            untrusted_workspace: false,
            workspace_authority: WorkspaceAuthority::Operator,
        }
    }
}

/// Who ended the loop. Never a statement about the work.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum StopOwner {
    /// The agent ended the turn itself.
    Agent,
    /// The user accepted a stop or cancellation control.
    User,
    /// A workflow governor stopped it: a budget, a cap, a no-progress rule.
    Governor,
    /// The model provider ended the turn with a provider-owned failure.
    Provider,
    /// The harness stopped it: a timeout, a lost connection.
    Harness,
    /// No producer-owned terminal reached this reader.
    Unknown,
}

impl StopOwner {
    fn as_str(self) -> &'static str {
        match self {
            Self::Agent => "agent",
            Self::User => "user",
            Self::Governor => "governor",
            Self::Provider => "provider",
            Self::Harness => "harness",
            Self::Unknown => "unknown",
        }
    }
}

/// The terminal record: completion and stop reason side by side, each with the
/// thing that decided it named, so neither can be read as the other.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct TerminalRecord {
    pub(super) completion: Completion,
    /// What decided `completion`. `completion_receipt` when the completion gate
    /// reached a verdict, `turn_status` when only the turn's own terminal state
    /// was available, `none` when neither was.
    pub(super) completion_source: &'static str,
    /// The producer-owned terminal label, verbatim. It is a wire value and
    /// stays one.
    pub(super) stop_reason: String,
    pub(super) stop_owner: StopOwner,
    /// Whether the run changed the workspace.
    ///
    /// A scorer that quarantines unverified runs out of its headline number
    /// must not quarantine a run that did nothing and was equally unchecked:
    /// that flatters every model that stops without trying, which is the same
    /// absence-reads-as-success shape one level along.
    pub(super) work_landed: bool,
    /// Whether `work_landed` was MEASURED or defaulted, so a reader can tell an
    /// observed false from an unknown one.
    pub(super) work_landed_source: &'static str,
}

/// Whether the turn's own incomplete reason says the stop was an ABSENT verdict
/// rather than an adverse one.
fn reason_is_unverified_completion(reason: Option<&str>) -> bool {
    matches!(
        reason,
        Some("agent_terminal_completion_unverified") | Some("completion_unverified")
    )
}

pub(super) fn terminal_record(turn: &AgentTurn, kind: Option<&str>) -> TerminalRecord {
    // Harn's typed terminal is the producer-owned answer to why the loop
    // stopped. The completion receipt carries it verbatim at the reporting
    // seam; `terminal_outcome` is the same record on paths with no receipt.
    // `incomplete_reason` is the host's classification of the settled turn and
    // is only a fallback. Reading it first would put completion and stop back in
    // one slot: `agent_terminal_completion_unverified` would hide the actual
    // `turn_end_judge_cap_reached` terminal that #8492 needs to retain.
    let stop_reason = terminal_field(turn, "reason")
        .map(str::to_string)
        .or_else(|| turn.incomplete_reason.clone())
        .or_else(|| turn.late_terminal.clone())
        .unwrap_or_else(|| "turn_ended".to_string());
    let stop_owner = match terminal_owner(turn) {
        Some(HarnAgentTerminalOwner::Agent) => StopOwner::Agent,
        Some(HarnAgentTerminalOwner::User) => StopOwner::User,
        Some(HarnAgentTerminalOwner::Policy) => StopOwner::Governor,
        Some(HarnAgentTerminalOwner::Provider) => StopOwner::Provider,
        Some(HarnAgentTerminalOwner::Harness) => StopOwner::Harness,
        // Unknown, unrecognized on the wire, or newer than these bindings
        // (harn#9368): never guessed into a named owner.
        Some(_) => StopOwner::Unknown,
        None if turn.budget_exhausted.is_some() => StopOwner::Governor,
        None if is_timeout_no_response(turn.incomplete_reason.as_deref())
            || matches!(
                turn.incomplete_reason.as_deref(),
                Some("frame_stream_closed" | "interrupted_forced" | "prompt_error")
            ) =>
        {
            StopOwner::Harness
        }
        None if turn.completed => StopOwner::Agent,
        None => StopOwner::Unknown,
    };

    // The gate's own verdict wins wherever it exists: it is the only source
    // here that actually checked anything.
    if let Some(receipt) = turn.completion_receipt.as_ref() {
        if let Some(verdict) = completion_from_receipt(receipt) {
            return TerminalRecord {
                completion: verdict.completion,
                completion_source: verdict.source,
                stop_reason,
                stop_owner,
                work_landed: verdict.saw_write.unwrap_or(false),
                work_landed_source: if verdict.saw_write.is_some() {
                    "completion_receipt"
                } else {
                    "unknown"
                },
            };
        }
    }

    // No receipt. The turn's terminal state is all there is, and it can only
    // separate "the agent finished this turn" from "something stopped it".
    let completion = if kind.is_none() {
        Completion::Complete
    } else if reason_is_unverified_completion(turn.incomplete_reason.as_deref()) {
        Completion::Unverified
    } else {
        Completion::Incomplete
    };
    // Harn's per-call mutation status still says what landed when no receipt
    // was written, as on a turn cut off by its time limit.
    let landed = WorkDone::from_tool_call_events(&turn.tool_call_events).measured_landed();
    TerminalRecord {
        completion,
        completion_source: if kind.is_none() {
            "turn_status"
        } else {
            "none"
        },
        stop_reason,
        stop_owner,
        work_landed: landed.unwrap_or(false),
        work_landed_source: if landed.is_some() {
            "tool_events"
        } else {
            "unknown"
        },
    }
}

fn terminal_field<'a>(turn: &'a AgentTurn, field: &str) -> Option<&'a str> {
    turn.completion_receipt
        .as_ref()
        .and_then(|receipt| receipt.get("terminal"))
        .and_then(|terminal| terminal.get(field))
        .or_else(|| {
            turn.terminal_outcome
                .as_ref()
                .and_then(|terminal| terminal.get(field))
        })
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn terminal_owner(turn: &AgentTurn) -> Option<HarnAgentTerminalOwner> {
    terminal_field(turn, "owner").map(HarnAgentTerminalOwner::from_wire)
}

#[cfg(test)]
pub(super) fn agent_turn_outcome(turn: &AgentTurn) -> AgentTurnOutcome {
    agent_turn_outcome_with_requirements(turn, AgentTurnOutcomeRequirements::default())
}

pub(super) fn agent_turn_outcome_with_requirements(
    turn: &AgentTurn,
    requirements: AgentTurnOutcomeRequirements,
) -> AgentTurnOutcome {
    let mut outcome = classify_agent_turn(turn, requirements);
    outcome.terminal = terminal_record(turn, outcome.kind);
    apply_completion_veto(turn, &mut outcome);
    if agent_turn_command_succeeds(&outcome) {
        outcome.error = None;
    }
    outcome
}

/// Project a rejected or unreported stop decision, or a red check, without changing check evidence.
fn apply_completion_veto(turn: &AgentTurn, outcome: &mut AgentTurnOutcome) {
    let Some(reason) = completion_veto_reason(turn.completion_receipt.as_ref()) else {
        return;
    };
    outcome.stop_refused = true;
    if outcome.kind.is_none() {
        outcome.kind = Some("agent_incomplete");
        let ending = if reason == CHECK_FAILED {
            translate("The run ended, but its checks did not pass.")
        } else {
            translate("agent turn ended, but its completion checks did not establish a result.")
        };
        outcome.error = Some(format!("{ending}{}", failed_check_sentence(turn)));
    }
}

/// The outcome vocabulary, unchanged. Split out so every early return here is
/// stamped with the same terminal record by its one caller above.
fn classify_agent_turn(
    turn: &AgentTurn,
    requirements: AgentTurnOutcomeRequirements,
) -> AgentTurnOutcome {
    // A budget event remains a failure unless the same settled turn carries
    // stronger evidence: Harn's typed natural terminal plus a real response.
    // The event may be observed after the agent finished, so it stays in the
    // result as structured metadata without overriding that later authority.
    let has_final_response = !turn.assistant_text.trim().is_empty();
    let natural_completion = turn.completed
        && has_final_response
        && turn_completed_naturally(
            turn.terminal_outcome.as_ref(),
            turn.terminal_sealed_after_response,
            has_final_response,
        );
    if turn.budget_exhausted.is_some() && !natural_completion {
        return AgentTurnOutcome {
            stop_refused: false,
            error: Some(budget_exhausted_message(turn)),
            kind: Some("budget_exhausted"),
            budget_exhausted: budget_exhausted_json(turn),
            terminal: placeholder_terminal_record(),
        };
    }
    if !turn.completed {
        let error = incomplete_message(turn, requirements);
        let outcome_kind = if is_timeout_no_response(turn.incomplete_reason.as_deref()) {
            "agent_timeout"
        } else {
            "agent_incomplete"
        };
        return AgentTurnOutcome {
            stop_refused: false,
            error: Some(error),
            kind: Some(outcome_kind),
            budget_exhausted: None,
            terminal: placeholder_terminal_record(),
        };
    }
    if turn.assistant_text.trim().is_empty() {
        return AgentTurnOutcome {
            stop_refused: false,
            error: Some(no_response_message(&turn.host_requests)),
            kind: Some("no_response"),
            budget_exhausted: None,
            terminal: placeholder_terminal_record(),
        };
    }
    if requirements.require_tool_call_events
        && turn.tool_call_events.is_empty()
        && turn_reached_llm_attempt(turn)
    {
        return AgentTurnOutcome {
            stop_refused: false,
            error: Some(tool_path_not_exercised_message(turn)),
            kind: Some("tool_path_not_exercised"),
            budget_exhausted: None,
            terminal: placeholder_terminal_record(),
        };
    }
    AgentTurnOutcome {
        stop_refused: false,
        error: None,
        kind: None,
        budget_exhausted: None,
        terminal: placeholder_terminal_record(),
    }
}

/// Overwritten by `agent_turn_outcome_with_requirements` before any caller sees
/// it. It exists so the classifier's early returns stay readable, and it is
/// deliberately the most conservative reading rather than a cheerful default:
/// if the stamp were ever skipped the record would say nothing was checked and
/// no stop owner was known, instead of inventing either fact.
fn placeholder_terminal_record() -> TerminalRecord {
    TerminalRecord {
        completion: Completion::Unverified,
        completion_source: "none",
        stop_reason: "turn_ended".to_string(),
        stop_owner: StopOwner::Unknown,
        work_landed: false,
        work_landed_source: "unknown",
    }
}

fn turn_reached_llm_attempt(turn: &AgentTurn) -> bool {
    turn.llm_call_count > 0 || turn.iteration_attempts > 0 || turn.observed_llm_call_attempts() > 0
}

fn tool_path_not_exercised_message(turn: &AgentTurn) -> String {
    // bc#5230 (F3 class-kill): demote the raw host-request trace to the compact
    // shared pointer instead of inlining the full join. The diagnostic counts
    // stay; the full ordered trace stays in the structured `host_requests` array.
    burin_tui_util::localized_format!(
        "agent turn completed after an LLM/mock attempt but produced zero tool_call_events (llm_calls: {llm_calls}, iteration_attempts: {iterations}, llm_call_attempts: {attempts}). {host_requests}.",
        llm_calls = turn.llm_call_count,
        iterations = turn.iteration_attempts,
        attempts = turn.observed_llm_call_attempts(),
        host_requests = host_request_summary(&turn.host_requests),
    )
}

/// Whether this outcome's exit code is zero.
///
/// The single decision the `completed` envelope field and the process exit
/// code must share (bc#9469): a completion receipt and a terminal record can
/// each answer "is this done" on their own, and before this seam existed the
/// exit code followed one answer while the `completed` field followed the
/// other. Both now read this one function.
pub(super) fn agent_turn_command_succeeds(outcome: &AgentTurnOutcome) -> bool {
    if outcome.stop_refused {
        return false;
    }
    let Some(kind) = outcome.kind else {
        return true;
    };
    // The exit code answers "is the work done", so it follows COMPLETION and
    // never the stop reason. This is the seam that decides whether the run is an
    // error at all, which is why the rule lives here: an error carrying exit
    // zero would be a contradiction, so a completed run stops being an error
    // rather than becoming a zero-coded one.
    //
    // A completion verdict cannot overrule a HARNESS fact, though. No response
    // and a lost turn are statements about what reached us, not about the work,
    // and a receipt claiming completion does not conjure the answer the caller
    // never received.
    outcome.terminal.completion == Completion::Complete
        && matches!(
            outcome.terminal.stop_owner,
            StopOwner::Agent | StopOwner::Governor
        )
        && !matches!(
            kind,
            "no_response" | "agent_timeout" | "tool_path_not_exercised"
        )
}

pub(super) fn agent_turn_command_error(
    outcome: &AgentTurnOutcome,
    mut value: Value,
) -> Option<CommandError> {
    let kind = outcome.kind?;
    if agent_turn_command_succeeds(outcome) {
        return None;
    }
    attach_agent_turn_outcome(outcome, &mut value);
    // An unverified run keeps a non-zero exit: telling a gate zero would say
    // unchecked work is finished work, and a gate handed zero cannot recover
    // the distinction, whereas a person handed non-zero can read the record and
    // see the work landed and nothing checked it.
    let exit_code = if kind == "no_response" {
        exit::NO_RESPONSE
    } else {
        exit::ERROR
    };
    Some(CommandError::new(exit_code, value))
}

/// Project the already-classified command outcome before persistence so the
/// canonical session event records the same vocabulary returned to callers.
pub(super) fn attach_agent_turn_outcome(outcome: &AgentTurnOutcome, value: &mut Value) {
    if let Some(object) = value.as_object_mut() {
        if agent_turn_command_succeeds(outcome) {
            object.remove("error");
            object.insert("incomplete_reason".to_string(), Value::Null);
        }
        if let Some(error) = outcome.error.as_ref() {
            object.insert("error".to_string(), serde_json::json!(error));
        }
        if let Some(kind) = outcome.kind {
            object.insert("outcome_kind".to_string(), serde_json::json!(kind));
        }
        // Overwrites whatever `envelope_completed` wrote when the envelope was
        // first built: that call sees only the driver's raw `turn.completed`
        // and the declared verifier, not the completion receipt or the typed
        // terminal this outcome already reconciled. `completed` and the exit
        // code must not disagree about the same run (bc#9469).
        object.insert(
            "completed".to_string(),
            serde_json::json!(agent_turn_command_succeeds(outcome)),
        );
        object.insert(
            "end_reason".to_string(),
            serde_json::json!(outcome.end_reason().as_str()),
        );
        let terminal = &outcome.terminal;
        object.insert(
            "completion".to_string(),
            serde_json::json!(terminal.completion.as_str()),
        );
        object.insert(
            "completion_source".to_string(),
            serde_json::json!(terminal.completion_source),
        );
        object.insert(
            "stop_reason".to_string(),
            serde_json::json!(terminal.stop_reason),
        );
        object.insert(
            "stop_owner".to_string(),
            serde_json::json!(terminal.stop_owner.as_str()),
        );
        object.insert(
            "work_landed".to_string(),
            serde_json::json!(terminal.work_landed),
        );
        object.insert(
            "work_landed_source".to_string(),
            serde_json::json!(terminal.work_landed_source),
        );
    }
}

fn budget_exhausted_json(turn: &AgentTurn) -> Option<Value> {
    turn.budget_exhausted
        .as_ref()
        .map(|status| serde_json::json!(status))
}

fn budget_exhausted_message(turn: &AgentTurn) -> String {
    let status = turn.budget_exhausted.as_ref();
    let kind = status
        .and_then(|status| status.kind.clone())
        .unwrap_or_else(|| "unknown".to_string());
    // The ceiling is enforced on the session's spend; `cost_usd` counts only
    // completed loop iterations, so a stop inside the first one read as $0.
    let spent = status.and_then(|status| status.session_cost_usd.or(status.cost_usd));
    let failed_check = failed_check_sentence(turn);
    let limit = match (BudgetCeilingFacts {
        kind: Some(kind.clone()),
        ..Default::default()
    })
    .ceiling()
    {
        BudgetCeiling::Iteration => Some("Stopped at the step limit."),
        BudgetCeiling::Time => Some("Stopped at the time limit for one message."),
        BudgetCeiling::Tokens => Some("Stopped at the token limit for one message."),
        _ => None,
    };
    if let Some(limit) = limit {
        return format!(
            "{}{failed_check} ({})",
            translate(limit),
            host_request_summary(&turn.host_requests)
        );
    }
    let ceiling = turn.spend_ceiling.as_ref();
    let cap = ceiling
        .and_then(|ceiling| ceiling.get("max_cost_usd"))
        .and_then(Value::as_f64);
    let setting = ceiling
        .and_then(|ceiling| ceiling.get("source"))
        .and_then(Value::as_str);
    // Harn names a stop on spent dollars `llm_cost_usd` and a refusal of a call
    // whose worst-case projection would cross the cap `total_budget_usd`.
    let usd_kind = matches!(
        status.and_then(|s| s.kind.as_deref()),
        Some("llm_cost_usd" | "total_budget_usd")
    );
    if let (true, Some(cap), Some(setting)) = (usd_kind, cap, setting) {
        // Four places: two would print a $0.0213 overrun as "$0.02 against the
        // $0.02 cap".
        let spent = spent
            .map(|spent| format!("${spent:.4}"))
            .unwrap_or_else(|| translate("an unreported amount").to_string());
        // Harn's own sentence says whether a call was refused before it ran,
        // which is why a run can stop having spent less than its cap.
        let detail = turn
            .terminal_outcome
            .as_ref()
            .and_then(|terminal| terminal.get("message"))
            .and_then(Value::as_str)
            .map(|message| format!(" Harn: {message}."))
            .unwrap_or_default();
        let stop = burin_tui_util::localized_format!(
            "Stopped at the spend cap: the run spent {spent} against the ${cap:.4} cap set by {setting}.{detail} Raise that setting to let a run spend more. {host_requests}.",
            spent = spent,
            cap = cap,
            setting = setting,
            detail = detail,
            host_requests = host_request_summary(&turn.host_requests),
        );
        return format!("{stop}{failed_check}");
    }
    let cost = spent
        .map(|cost| format!("${cost:.4}"))
        .unwrap_or_else(|| translate("unknown").to_string());
    let stop = burin_tui_util::localized_format!(
        "agent turn hit a hard budget ceiling (kind: {kind}, spend: {cost}). {host_requests}.",
        kind = kind,
        cost = cost,
        host_requests = host_request_summary(&turn.host_requests),
    );
    format!("{stop}{failed_check}")
}

#[path = "outcome/incomplete_message.rs"]
mod incomplete_message;
pub(super) use incomplete_message::incomplete_message;

#[cfg(test)]
#[path = "outcome_stop_owner_tests.rs"]
mod stop_owner_tests;

#[cfg(test)]
#[path = "outcome_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "outcome/localization_tests.rs"]
mod localization_tests;
