//! Shared turn-stop / error classification for the Rust TUI (burin#3757 PR2).
//!
//! Before this module TWO stringly-typed classifiers switched on the SAME harn
//! error substrings independently, and could drift out of agreement:
//!   * interactive: `app/src/core/errors.rs::turn_error_notice` — mapped ~5
//!     substring families to a friendly UI `{transcript, status}` notice
//!     (tool-policy → `/restart-harn`, provider/key → `/model` + `/keys`, rate
//!     limit, timeout, and a generic fallback that echoes a cleaned cause).
//!   * headless: `headless/src/runner.rs::classify_bare_error_outcome_kind` —
//!     mapped a malformed/`agent_loop:`/`tool_caller`/`session/prompt error`
//!     throw to the eval `outcome_kind` `tool_dispatch_failed`, everything else
//!     to `loop_exit_untagged`.
//!
//! Two ordered switches over overlapping substrings maintained in two files is a
//! latent correctness gap: an input that matches predicates from BOTH families
//! (e.g. a provider misconfig surfaced *through* the agent loop) is resolved by
//! whichever order each file happens to use, so the surfaces can classify the
//! same failure into semantically different buckets. [`classify_turn_stop`] is
//! now the ONE place the harn error substrings are matched; each surface renders
//! its own presentation ([`TurnStopClass`] → notice, or → `outcome_kind`) on top
//! of the shared class.
//!
//! ## Precedence
//!
//! The unified order is **root-cause first**: tool-policy, then provider
//! misconfiguration, rate limit, and timeout, and only THEN the generic
//! agent-loop dispatch signature. Harn stamps `agent_loop:` / `session/prompt
//! error` on almost anything that throws inside the loop, so it is the LEAST
//! specific signal and must not mask a concrete root cause. This order is chosen
//! so the interactive surface is byte-identical for every input (its old order
//! already put tool-policy/provider/rate/timeout ahead of its generic fallback,
//! and the new agent-loop branch only fires where the old interactive classifier
//! fell through to that same fallback). The headless surface is byte-identical
//! for every single-signature input; the only reconciled change is on
//! multi-signature *collision* strings, where a concrete root cause now wins
//! over the generic `agent_loop:` wrapper instead of being mislabeled
//! `tool_dispatch_failed` (see the crate tests).

use std::collections::HashMap;

use burin_tui_protocol::{HarnAgentTerminalClass, HarnPromptErrorData, ToolCallLifecycle};
use burin_tui_util::localization::translate;
use serde_json::Value;

use crate::{tool_call_dedup_key, ToolCallEvent};

use crate::policy_stop::policy_stop_sentence;
pub use crate::policy_stop::{
    inference_refusal_summary, inference_route_refusal_summary, policy_stop_remedy,
    policy_stop_summary, reason_names_policy_stop, InferenceRefusalCause, PolicyStopSurface,
    REPEATED_DENIAL_REASON, TOOL_POLICY_TERMINAL_CLASS,
};

/// The single taxonomy of why a turn stopped, derived from the union of both
/// surfaces' switch bodies. Presentation (friendly wording, `outcome_kind`
/// strings) stays surface-specific; only this classification is shared.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TurnStopClass {
    /// The provider rejected the request because the model's context window was
    /// exhausted.
    ContextOverflow,
    /// A bridged builtin / tool was blocked by the current execution policy.
    /// Interactive substrings: `tool_rejected`, `exceeds execution policy`,
    /// `bridged builtin`.
    ToolPolicyRejected,
    /// An internal helper reached for a host-bridge tool the host does not
    /// implement — the JSON-RPC `-32601` "method not found" class, e.g.
    /// `host bridge tool 'X' is not implemented by BurinHostResponder`. Like
    /// [`ToolPolicyRejected`] this is an INTERNAL-helper wiring failure, not a
    /// model give-up; headless tags it `tool_dispatch_failed`.
    HostBridgeUnimplemented,
    /// No model/provider is ready for the session: missing/invalid credentials
    /// or no configured provider. Interactive `looks_like_model_configuration_error`.
    ProviderMisconfigured,
    /// The configured provider is temporarily unavailable because it is
    /// overloaded, returning server errors, unreachable, or behind an open
    /// circuit breaker.
    ProviderUnavailable,
    /// The provider account is out of credit or over a hard spend or quota
    /// limit. Harn tells it apart from a rate limit by the provider's billing
    /// code; a retry sends the same request into the same refusal.
    ProviderBilling,
    /// The provider refused the request under its content policy.
    ProviderContentPolicy,
    /// The model provider or gateway paused new requests, for example at an
    /// account spending limit. The provider account owns the remedy; a later
    /// retry or another model recovers.
    ManagedSpendPaused,
    /// The provider or gateway account's allowance is unavailable. A source
    /// message from the gateway, when present, carries its own remedy.
    ManagedAllowanceUnavailable,
    /// The model provider is rate limiting the session. Interactive `rate limit`,
    /// `429`.
    RateLimited,
    /// The model did not respond before the turn timeout. Interactive
    /// `timed out`, `timeout`.
    Timeout,
    /// A Harn-owned local resource, such as the durable session store, could not
    /// acquire its bounded lease or database lock for this turn.
    ResourceBusy,
    /// The agent loop threw a dispatch/protocol failure before any terminal
    /// status — most importantly a missing/empty `tool_name`, or a generic
    /// `agent_loop:` / `session/prompt error` / `tool_caller` throw. This is a
    /// HARNESS dispatch failure, not a model give-up; headless tags it
    /// `tool_dispatch_failed`.
    AgentLoopProtocolFailure,
    /// A plain thrown error with no recognized signature. Interactive echoes a
    /// cleaned cause in its fallback notice; headless tags `loop_exit_untagged`.
    GenericThrow,
    /// Harn reported a terminal class this build of Burin was not generated
    /// from. The wire value survives on `HarnPromptErrorData::terminal_class`
    /// for the notice; this variant keeps a pin skew from reading as a real
    /// generic throw, which is what folding it into [`Self::GenericThrow`] did.
    UnrecognizedTerminalClass,
}

impl TurnStopClass {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ContextOverflow => "context_overflow",
            Self::ToolPolicyRejected => "tool_policy_rejected",
            Self::HostBridgeUnimplemented => "host_bridge_unimplemented",
            Self::ProviderMisconfigured => "provider_misconfigured",
            Self::ProviderUnavailable => "provider_unavailable",
            Self::ProviderBilling => "provider_billing",
            Self::ProviderContentPolicy => "provider_content_policy",
            Self::ManagedSpendPaused => "managed_spend_paused",
            Self::ManagedAllowanceUnavailable => "managed_allowance_unavailable",
            Self::RateLimited => "rate_limited",
            Self::Timeout => "timeout",
            Self::ResourceBusy => "resource_busy",
            Self::AgentLoopProtocolFailure => "agent_loop_protocol_failure",
            Self::GenericThrow => "generic_throw",
            Self::UnrecognizedTerminalClass => "unrecognized_terminal_class",
        }
    }
}

/// Classify a failed `session/prompt` response.
///
/// New Harn runtimes own the class in versioned `error.data`. Malformed typed
/// data fails closed to `GenericThrow`; a well-formed class this build does not
/// know is [`TurnStopClass::UnrecognizedTerminalClass`], so a pin skew stays
/// distinguishable from a real generic throw. Text matching is reserved for old
/// runtimes that omitted `error.data` entirely.
#[must_use]
pub fn classify_prompt_error(raw_error: &str, data: Option<&Value>) -> TurnStopClass {
    let Some(data) = data else {
        return classify_turn_stop(raw_error);
    };
    HarnPromptErrorData::decode(data)
        .map(|data| turn_stop_class_for(&data.terminal_class))
        .unwrap_or(TurnStopClass::GenericThrow)
}

/// Harn's wire spelling of the managed-spend terminal class. Matched through
/// `as_str` because bindings generated before Harn named the class decode it as
/// `Unrecognized`, and bindings generated after decode it as a unit variant.
const MANAGED_SPEND_PAUSED: &str = "managed_spend_paused";

/// The one projection of Harn's terminal class onto Burin's stop taxonomy.
///
/// Harn grows this vocabulary between releases (harn#9368), so the generated
/// enum is matched with a fallback: a class this build does not place,
/// including one newer than its bindings, becomes
/// [`TurnStopClass::UnrecognizedTerminalClass`] and keeps its wire name on
/// `HarnPromptErrorData::terminal_class`. It never reads as success, a retry
/// hint, or a generic throw.
#[must_use]
pub fn turn_stop_class_for(class: &HarnAgentTerminalClass) -> TurnStopClass {
    match class {
        HarnAgentTerminalClass::ContextOverflow => TurnStopClass::ContextOverflow,
        HarnAgentTerminalClass::ProviderMisconfigured => TurnStopClass::ProviderMisconfigured,
        HarnAgentTerminalClass::ProviderUnavailable => TurnStopClass::ProviderUnavailable,
        HarnAgentTerminalClass::ProviderBilling => TurnStopClass::ProviderBilling,
        HarnAgentTerminalClass::ProviderContentPolicy => TurnStopClass::ProviderContentPolicy,
        HarnAgentTerminalClass::RateLimited => TurnStopClass::RateLimited,
        HarnAgentTerminalClass::Timeout => TurnStopClass::Timeout,
        HarnAgentTerminalClass::ResourceBusy => TurnStopClass::ResourceBusy,
        HarnAgentTerminalClass::ToolPolicyRejected => TurnStopClass::ToolPolicyRejected,
        HarnAgentTerminalClass::HostBridgeUnimplemented => TurnStopClass::HostBridgeUnimplemented,
        HarnAgentTerminalClass::AgentLoopProtocolFailure | HarnAgentTerminalClass::ParseDropped => {
            TurnStopClass::AgentLoopProtocolFailure
        }
        HarnAgentTerminalClass::GenericThrow => TurnStopClass::GenericThrow,
        HarnAgentTerminalClass::ManagedAllowanceUnavailable => {
            TurnStopClass::ManagedAllowanceUnavailable
        }
        other if other.as_str() == MANAGED_SPEND_PAUSED => TurnStopClass::ManagedSpendPaused,
        _ => TurnStopClass::UnrecognizedTerminalClass,
    }
}

/// Classify a raw harn error/stop string into the shared [`TurnStopClass`]. This
/// is THE one place the harn error substrings are matched. Pure and total.
pub fn classify_turn_stop(raw_error: &str) -> TurnStopClass {
    let lower = raw_error.to_ascii_lowercase();

    // Root-cause signals first (see the module precedence note).
    if lower.contains("context_overflow") {
        return TurnStopClass::ContextOverflow;
    }
    if lower.contains("tool_rejected")
        || lower.contains("exceeds execution policy")
        || lower.contains("bridged builtin")
    {
        return TurnStopClass::ToolPolicyRejected;
    }
    // A host-bridge `-32601` "not implemented" is another concrete internal
    // wiring root cause. It must be matched ahead of the generic agent-loop
    // wrapper (harn stamps that on almost anything that throws in the loop).
    if is_host_bridge_unimplemented(&lower) {
        return TurnStopClass::HostBridgeUnimplemented;
    }
    if is_provider_misconfigured(&lower) {
        return TurnStopClass::ProviderMisconfigured;
    }
    if lower.contains("rate limit") || lower.contains("429") {
        return TurnStopClass::RateLimited;
    }
    if lower.contains("timed out") || lower.contains("timeout") {
        return TurnStopClass::Timeout;
    }
    // The generic agent-loop dispatch wrapper is the LEAST specific signal.
    if is_agent_loop_dispatch_failure(&lower) {
        return TurnStopClass::AgentLoopProtocolFailure;
    }
    TurnStopClass::GenericThrow
}

/// Project a [`TurnStopClass`] onto the persisted `outcome_kind` vocabulary the
/// portal / eval meter already consume. A harness dispatch/wiring failure
/// (agent-loop protocol throw, host-bridge-unimplemented) is
/// `tool_dispatch_failed`; typed transient resource contention is
/// `runtime_resource_busy`; every other class folds into the
/// `loop_exit_untagged` catch-all. This is the ONE owner of that projection,
/// shared by the headless eval writer and the interactive TUI conversation
/// writer (burin#4815) so both surfaces tag an identical failure identically.
#[must_use]
pub fn outcome_kind_for_stop(class: TurnStopClass) -> &'static str {
    match class {
        TurnStopClass::AgentLoopProtocolFailure | TurnStopClass::HostBridgeUnimplemented => {
            "tool_dispatch_failed"
        }
        TurnStopClass::ResourceBusy => "runtime_resource_busy",
        TurnStopClass::ToolPolicyRejected
        | TurnStopClass::ContextOverflow
        | TurnStopClass::ProviderMisconfigured
        | TurnStopClass::ProviderUnavailable
        | TurnStopClass::ProviderBilling
        | TurnStopClass::ProviderContentPolicy
        | TurnStopClass::ManagedSpendPaused
        | TurnStopClass::ManagedAllowanceUnavailable
        | TurnStopClass::RateLimited
        | TurnStopClass::Timeout
        | TurnStopClass::GenericThrow
        | TurnStopClass::UnrecognizedTerminalClass => "loop_exit_untagged",
    }
}

/// Whether physical provider evidence establishes a request. Missing evidence
/// is unknown, even when the loop reported iterations or logical attempts.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ModelReach {
    /// Physical provider evidence was not reported.
    #[default]
    Unknown,
    /// At least one physical provider request was observed.
    Reached,
    /// The producer explicitly measured zero physical provider requests.
    NotReached,
}

impl ModelReach {
    #[must_use]
    pub fn from_provider_requests(requests: Option<u64>) -> Self {
        match requests {
            Some(0) => Self::NotReached,
            Some(_) => Self::Reached,
            None => Self::Unknown,
        }
    }
}

/// Whether the settled turn carries a user-visible assistant response.
///
/// This is typed evidence because a stop classification and an answer are
/// independent facts: a policy can stop an incomplete turn after the model has
/// already answered. Presenters must not infer absence from `completed=false`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum TurnAnswerState {
    #[default]
    Absent,
    Present,
}

impl TurnAnswerState {
    #[must_use]
    pub fn from_text(text: &str) -> Self {
        if text.trim().is_empty() {
            Self::Absent
        } else {
            Self::Present
        }
    }
}

/// Evidence a stop explanation may claim about the settled turn.
///
/// Tool outcomes are tallied from the canonical Harn lifecycle events both
/// surfaces collect; model reach and answer state are filled from each
/// surface's settled turn projection.
///
/// A stop explanation that asserts a cause has to get that cause from somewhere.
/// Before bc#5347 the no-progress prose asserted a FIXED one — "its tool calls
/// were not being recognized" — which contradicted every run whose calls parsed
/// and ran cleanly. These counts are the evidence the prose is derived from
/// instead, so the sentence a user reads is a report of the run rather than a
/// stock narrative.
///
/// The category buckets are subsets of [`Self::failed`]: a failed call is
/// counted once in `failed` and once in whichever cause bucket its Harn
/// `errorCategory` names.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StopEvidence {
    /// Whether the turn ever got as far as asking a model for a response.
    ///
    /// A turn cut off before its first model call has told us nothing about the
    /// model, so a stop explanation must not describe one. See [`ModelReach`].
    pub model_reach: ModelReach,
    /// Whether this turn produced a visible assistant response before stopping.
    pub answer_state: TurnAnswerState,
    /// Calls that ran and succeeded.
    pub completed: usize,
    /// Every call that reached a failed/aborted terminal state.
    pub failed: usize,
    /// Calls whose text never resolved into a parseable call, so they never
    /// ran. This is the ONLY evidence that supports a "not recognized" reading.
    pub unreadable: usize,
    /// Calls refused because their arguments did not match the tool's schema.
    pub invalid_arguments: usize,
    /// Calls the loop detector skipped as a repeat of one already made.
    pub loop_skipped: usize,
    /// Calls the permission policy or the user refused.
    pub denied: usize,
    /// Calls that failed on the machinery around the agent rather than on its
    /// own work: the host bridge, an MCP server, the network, a contended local
    /// resource, or a tool timeout.
    pub environment: usize,
    /// Harn's verdict that this run did not do the work, when its terminal
    /// policy convicted it (harn#7915). `None` means the rule did not fire,
    /// never that it was not evaluated.
    pub abandonment: Option<AbandonmentEvidence>,
}

/// Why Harn convicted a run of not doing the work, and the tally that proved it.
///
/// Harn's own counts, carried verbatim. Both surfaces could tally tool-call
/// events themselves, but Harn decides per call with the structured reader that
/// feeds its session name lists, and a second tally that may disagree about
/// whether a call succeeded would let the same run be abandoned in one sentence
/// and finished in another.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AbandonmentEvidence {
    pub cause: AbandonmentCause,
    /// Tool calls the run made.
    pub attempted: u64,
    /// How many of them Harn counted as successful. A conviction on
    /// [`AbandonmentCause::NoToolCallSucceeded`] means this is zero.
    pub succeeded: u64,
}

/// The abandonment causes Harn names.
///
/// [`Self::Unrecognized`] is not a fourth cause; it is what an unfamiliar one
/// decodes to, so a cause a later Harn adds reaches a reader as an unexplained
/// stop rather than being silently read as one of the three below.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AbandonmentCause {
    NoToolCallSucceeded,
    RequiredToolMissing,
    DeclaredArtifactMissing,
    Unrecognized,
}

impl AbandonmentCause {
    #[must_use]
    pub fn from_wire(value: &str) -> Self {
        match value {
            "no_tool_call_succeeded" => Self::NoToolCallSucceeded,
            "required_tool_missing" => Self::RequiredToolMissing,
            "declared_artifact_missing" => Self::DeclaredArtifactMissing,
            _ => Self::Unrecognized,
        }
    }
}

impl AbandonmentEvidence {
    /// Read Harn's abandonment record off the wire.
    ///
    /// `None` for anything that is not an object carrying a `cause`, so a
    /// malformed report reads as no conviction rather than as a conviction with
    /// invented numbers.
    #[must_use]
    pub fn from_wire(record: Option<&serde_json::Value>) -> Option<Self> {
        let record = record?.as_object()?;
        let cause = AbandonmentCause::from_wire(record.get("cause")?.as_str()?);
        Some(Self {
            cause,
            attempted: record
                .get("attempted_tool_calls")
                .and_then(serde_json::Value::as_u64)
                .unwrap_or(0),
            succeeded: record
                .get("succeeded_tool_calls")
                .and_then(serde_json::Value::as_u64)
                .unwrap_or(0),
        })
    }

    /// The plain-language sentence for this conviction.
    ///
    /// Says what happened to the run's work before naming any mechanism, and
    /// reports the tally rather than asserting a cause the counts do not show.
    #[must_use]
    fn sentence(self) -> String {
        let attempted = self.attempted;
        let succeeded = self.succeeded;
        match self.cause {
            AbandonmentCause::NoToolCallSucceeded if attempted == 1 => translate(
                "The agent stopped without finishing the work: it made 1 tool call and none of them succeeded, so nothing it set out to do actually happened.",
            ).to_string(),
            AbandonmentCause::NoToolCallSucceeded => burin_tui_util::localized_format!(
                "The agent stopped without finishing the work: it made {attempted} tool calls and none of them succeeded, so nothing it set out to do actually happened.",
                attempted = attempted,
            ),
            AbandonmentCause::RequiredToolMissing => {
                translate("The agent stopped without finishing the work: a tool this task requires never ran successfully.")
                    .to_string()
            }
            AbandonmentCause::DeclaredArtifactMissing => {
                translate("The agent stopped without finishing the work: a file this task was supposed to produce does not exist.")
                    .to_string()
            }
            AbandonmentCause::Unrecognized if attempted == 1 => burin_tui_util::localized_format!(
                "The agent stopped without finishing the work, for a reason this build does not recognize. It made 1 tool call and {succeeded} succeeded.",
                succeeded = succeeded,
            ),
            AbandonmentCause::Unrecognized => burin_tui_util::localized_format!(
                "The agent stopped without finishing the work, for a reason this build does not recognize. It made {attempted} tool calls and {succeeded} succeeded.",
                attempted = attempted,
                succeeded = succeeded,
            ),
        }
    }
}

fn answer_state_sentence(answer_state: TurnAnswerState) -> &'static str {
    match answer_state {
        TurnAnswerState::Absent => translate(" No answer was produced this turn."),
        TurnAnswerState::Present => {
            translate(" The turn did produce an assistant response; inspect it before retrying.")
        }
    }
}

impl StopEvidence {
    /// Tally the terminal outcome of each distinct tool call. Non-terminal
    /// (`pending`/`in_progress`) updates carry no outcome; a call that reports
    /// several terminal updates keeps its last one.
    #[must_use]
    pub fn from_tool_call_events(events: &[ToolCallEvent]) -> Self {
        let mut outcomes: HashMap<&str, (ToolCallLifecycle, Option<&str>)> = HashMap::new();
        for event in events {
            let lifecycle = ToolCallLifecycle::from_wire(&event.status);
            if lifecycle.is_terminal() {
                // One call can arrive under two id spellings (burin#2244), so
                // key on the same dedup key the tool-call ledger uses.
                outcomes.insert(
                    tool_call_dedup_key(&event.tool_call_id),
                    (lifecycle, event.error_category.as_deref()),
                );
            }
        }

        let mut evidence = Self::default();
        for (lifecycle, category) in outcomes.into_values() {
            if lifecycle == ToolCallLifecycle::Completed {
                evidence.completed += 1;
                continue;
            }
            // A call the stop itself cut short reports no outcome of its own, so
            // it is evidence of nothing about why the turn stalled.
            if burin_tui_protocol::error_category_is_stop_cutoff(category) {
                continue;
            }
            evidence.failed += 1;
            // Harn reports a streaming candidate that never resolved as
            // `status: failed` with `errorCategory: parse_aborted`; other paths
            // use a bare `parse_aborted` status. Both mean the same thing.
            if lifecycle == ToolCallLifecycle::ParseAborted {
                evidence.unreadable += 1;
                continue;
            }
            match category.unwrap_or("") {
                "parse_aborted" => evidence.unreadable += 1,
                "schema_validation" => evidence.invalid_arguments += 1,
                "rejected_loop" => evidence.loop_skipped += 1,
                "permission_denied" => evidence.denied += 1,
                // `environment` is Harn's host-provisioning category and since
                // harn#5537 it reaches the wire under its own name rather than
                // folded into `host_bridge_error`. Both still land here: the
                // remedy for either is to fix the host, not the agent's work,
                // and reading both keeps older transcripts classified the same.
                "host_bridge_error" | "mcp_server_error" | "network" | "resource_busy"
                | "timeout" | "environment" => evidence.environment += 1,
                _ => {}
            }
        }
        evidence
    }
}

/// The sentence naming why a no-progress/thrash stop stalled, chosen from what
/// the run's tool calls actually did. Leads with a space so callers can append
/// it, and reports the most specific cause the evidence supports.
fn stall_cause_sentence(evidence: &StopEvidence) -> String {
    let calls = |count: usize, singular: &str, plural: fn(usize) -> String| {
        if count == 1 {
            translate(singular).to_string()
        } else {
            plural(count)
        }
    };
    if evidence.unreadable > 0 {
        return calls(
            evidence.unreadable,
            " One tool call could not be read, so it never ran.",
            |count| {
                burin_tui_util::localized_format!(
                    " {count} tool calls could not be read, so they never ran.",
                    count = count
                )
            },
        );
    }
    if evidence.invalid_arguments > 0 {
        return calls(
            evidence.invalid_arguments,
            " One tool call was rejected because its arguments did not match the tool.",
            |count| {
                burin_tui_util::localized_format!(" {count} tool calls were rejected because their arguments did not match the tool.", count = count)
            },
        );
    }
    if evidence.loop_skipped > 0 {
        return calls(
            evidence.loop_skipped,
            " One tool call was skipped for repeating a call already made.",
            |count| {
                burin_tui_util::localized_format!(
                    " {count} tool calls were skipped for repeating calls already made.",
                    count = count
                )
            },
        );
    }
    if evidence.denied > 0 {
        return calls(
            evidence.denied,
            " One tool call was denied by the current permission policy.",
            |count| {
                burin_tui_util::localized_format!(
                    " {count} tool calls were denied by the current permission policy.",
                    count = count
                )
            },
        );
    }
    if evidence.environment > 0 {
        return calls(
            evidence.environment,
            " One tool call failed on the machinery around the agent (the host bridge, an MCP server, the network, or a timeout) rather than on its own work.",
            |count| burin_tui_util::localized_format!(" {count} tool calls failed on the machinery around the agent (the host bridge, an MCP server, the network, or timeouts) rather than on its own work.", count = count),
        );
    }
    if evidence.failed > 0 {
        return calls(
            evidence.failed,
            " One tool call ran and returned an error.",
            |count| {
                burin_tui_util::localized_format!(
                    " {count} tool calls ran and returned errors.",
                    count = count
                )
            },
        );
    }
    if evidence.completed > 0 {
        return translate(" Its tool calls ran normally, so repeated work rather than a broken tool call is what stalled it.")
            .to_string();
    }
    translate(" It never called a tool this turn.").to_string()
}

enum TurnTimeLimit {
    Inactivity,
    Overall,
}

fn before_first_model_call_sentence(limit: TurnTimeLimit) -> String {
    translate(match limit {
        TurnTimeLimit::Inactivity => "The turn reached its inactivity time limit before it ever called a model, so there was no response to wait for. The time went to getting the run started, not to the model — check how long startup is taking rather than the model or the task.",
        TurnTimeLimit::Overall => "The turn reached its overall time limit before it ever called a model, so there was no response to wait for. The time went to getting the run started, not to the model — check how long startup is taking rather than the model or the task.",
    }).to_string()
}

/// Translate the machine `incomplete_reason` Harn stamps on a non-completed turn
/// (`agent_terminal_<kind>`, an inactivity/wall-clock timeout code, or a bare
/// fallback) into one plain-language sentence a first-time user can act on.
///
/// This is the Burin half of the live-bytes doctrine's L3/L4 layer: the machine
/// reason is authoritative and callers MUST preserve it as forensics (the
/// `incomplete_reason` field, the `terminal` checkpoint, and the raw
/// host-request trace all stay intact) — this function only translates it for a
/// human without discarding it. It is the ONE owner of that translation, shared
/// by the headless `--print-json` envelope and the interactive TUI so an
/// identical stop reads identically on both surfaces.
///
/// The no-progress and thrash stops are the ones that owe the user a CAUSE, so
/// they take theirs from `evidence` rather than asserting one (bc#5347). Every
/// other kind describes a stop whose cause is the reason code itself.
///
/// Unknown `agent_terminal_<kind>` codes Harn may add later degrade to a
/// humanized-kind sentence rather than regressing to a raw trace dump.
#[must_use]
pub fn incomplete_reason_summary(reason: &str, evidence: &StopEvidence) -> String {
    // A policy stop is classified before the kind switch, because its kind is
    // `runtime_error` and the switch would call a refusal a crash. Every surface
    // reaching this humanizer gets the same answer; only the remedy clause,
    // which needs the policy in force, is left to the interactive caller.
    if reason_names_policy_stop(reason) {
        return policy_stop_sentence(reason.contains(REPEATED_DENIAL_REASON));
    }
    let terminal_kind = reason.strip_prefix("agent_terminal_");
    match terminal_kind.unwrap_or(reason) {
        "policy_no_progress"
        | "no_progress"
        | "no_progress_loop"
        | "no_progress_signature_stall" => {
            format!(
                "{}{}{}",
                translate("The agent stopped because it was not making progress — several turns ran without changing the task."),
                stall_cause_sentence(evidence),
                answer_state_sentence(evidence.answer_state),
            )
        }
        "policy_thrash"
        | "thrash_hard_stop"
        | "thrash"
        | "signature_recurred_hard"
        | "no_progress_hard_floor" => {
            format!(
                "{}{}{}",
                translate("The agent stopped after repeating the same non-progressing action too many times (a thrash loop)."),
                stall_cause_sentence(evidence),
                answer_state_sentence(evidence.answer_state),
            )
        }
        "policy_stop" => translate(
            "The agent stopped early on a workflow policy rule before finishing this turn.",
        )
        .to_string(),
        // `completion_unverified` covers several unrelated stops, so the kind
        // alone can only produce "internal reason: completion unverified". When
        // Harn convicted the run it also said WHY, and that is the sentence a
        // reader needs. Without the record this falls through to the generic
        // arm below rather than guessing.
        "completion_unverified" if evidence.abandonment.is_some() => {
            let abandonment = evidence.abandonment.expect("guarded by the arm above");
            format!(
                "{}{}",
                abandonment.sentence(),
                answer_state_sentence(evidence.answer_state),
            )
        }
        "inactivity_timeout"
        | "inactivity_timeout_no_response"
        | "inactivity_timeout_with_terminal_status" => {
            if evidence.model_reach == ModelReach::NotReached {
                return before_first_model_call_sentence(TurnTimeLimit::Inactivity);
            }
            translate("The agent went idle without producing a response before the inactivity time limit.")
                .to_string()
        }
        "wall_clock_timeout" => {
            if evidence.model_reach == ModelReach::NotReached {
                return before_first_model_call_sentence(TurnTimeLimit::Overall);
            }
            translate("The agent ran past the overall time limit for this turn before finishing.")
                .to_string()
        }
        // Sparse checkpoints name the owner. A typed terminal class selects
        // the shared product notice in TerminalStop.
        "provider_error" => {
            translate("The agent stopped because the model provider returned an error.").to_string()
        }
        // Harn's terminal kind for a run a ceiling ended. The stop card names
        // which ceiling; this line outlives the card in the transcript.
        "policy_budget" => crate::stop_notice::ceiling_text("unknown"),
        other if terminal_kind.is_some() => {
            // An `agent_terminal_<kind>` Harn may introduce later: keep the
            // machine kind visible in prose, never as a raw host-request dump.
            burin_tui_util::localized_format!(
                "The agent stopped before finishing this turn (internal reason: {reason}).",
                reason = other.replace('_', " "),
            )
        }
        _ => translate("The agent did not finish this turn.").to_string(),
    }
}

/// The interactive `looks_like_model_configuration_error` predicate, verbatim.
/// Expects an already-lowercased string.
fn is_provider_misconfigured(lower: &str) -> bool {
    (lower.contains("not configured")
        || lower.contains("no llm")
        || lower.contains("no model")
        || lower.contains("missing api key")
        || lower.contains("api key")
        || lower.contains("credential")
        || lower.contains("unauthorized")
        || lower.contains("authentication"))
        && (lower.contains("llm")
            || lower.contains("model")
            || lower.contains("provider")
            || lower.contains("key")
            || lower.contains("credential"))
}

/// A host-bridge tool the host does not implement — the JSON-RPC `-32601`
/// "method not found" class. Expects an already-lowercased string.
fn is_host_bridge_unimplemented(lower: &str) -> bool {
    lower.contains("-32601")
        || lower.contains("host bridge tool")
        || lower.contains("not implemented by burinhostresponder")
}

/// The headless `tool_dispatch_failed` predicate, verbatim (missing/empty
/// `tool_name` plus the generic agent-loop / prompt-error / tool_caller throw).
/// Expects an already-lowercased string.
fn is_agent_loop_dispatch_failure(lower: &str) -> bool {
    lower.contains("missing `tool_name`")
        || lower.contains("missing tool_name")
        || lower.contains("empty tool name")
        || lower.contains("empty_tool_name")
        || lower.contains("tool name is empty")
        || lower.contains("agent_loop:")
        || lower.contains("session/prompt error")
        || lower.contains("tool_caller")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_abandoned_run_reports_its_cause_instead_of_the_terminal_kind() {
        // Without the record the only sentence available is the terminal kind,
        // which names no cause. Assert the kind-only wording is GONE, or a
        // projection that silently stopped delivering the record would keep
        // passing a test that only checked the new sentence was possible.
        let record = serde_json::json!({
            "cause": "no_tool_call_succeeded",
            "attempted_tool_calls": 1,
            "succeeded_tool_calls": 0,
        });
        let evidence = StopEvidence {
            abandonment: AbandonmentEvidence::from_wire(Some(&record)),
            ..StopEvidence::default()
        };
        let summary = incomplete_reason_summary("agent_terminal_completion_unverified", &evidence);
        assert!(summary.contains("none of them succeeded"), "{summary}");
        assert!(summary.contains("1 tool call"), "{summary}");
        assert!(!summary.contains("internal reason"), "{summary}");
    }

    #[test]
    fn an_unconvicted_run_keeps_the_kind_only_sentence() {
        // The negative control for the arm above: no record, no invented cause.
        let summary = incomplete_reason_summary(
            "agent_terminal_completion_unverified",
            &StopEvidence::default(),
        );
        assert!(
            summary.contains("internal reason: completion unverified"),
            "{summary}"
        );
    }

    #[test]
    fn an_unfamiliar_abandonment_cause_is_not_read_as_a_known_one() {
        // A cause a later Harn adds must reach the reader as unexplained rather
        // than being absorbed into whichever arm happens to be first.
        let record = serde_json::json!({
            "cause": "some_future_cause",
            "attempted_tool_calls": 3,
            "succeeded_tool_calls": 2,
        });
        let evidence = StopEvidence {
            abandonment: AbandonmentEvidence::from_wire(Some(&record)),
            ..StopEvidence::default()
        };
        let summary = incomplete_reason_summary("agent_terminal_completion_unverified", &evidence);
        assert!(summary.contains("does not recognize"), "{summary}");
        assert!(summary.contains("3 tool calls"), "{summary}");
    }

    #[test]
    fn a_malformed_abandonment_record_is_no_conviction() {
        // A report with no `cause` must not become a conviction with invented
        // numbers; it reads as no conviction at all.
        assert_eq!(
            AbandonmentEvidence::from_wire(Some(&serde_json::json!({"attempted_tool_calls": 4}))),
            None,
        );
        assert_eq!(AbandonmentEvidence::from_wire(None), None);
    }

    #[test]
    fn typed_prompt_error_is_authoritative_over_misleading_prose() {
        let data = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "tool_policy_rejected",
        });
        assert_eq!(
            classify_prompt_error(
                "provider rate limit 429 in /tmp/run-429/result",
                Some(&data)
            ),
            TurnStopClass::ToolPolicyRejected,
        );

        let unavailable = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_unavailable",
        });
        assert_eq!(
            classify_prompt_error("an arbitrary provider message", Some(&unavailable)),
            TurnStopClass::ProviderUnavailable,
        );

        // An out-of-credit 429 is a billing stop, not a rate limit: the prose
        // says 429, the typed class decides.
        let billing = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "provider_billing",
        });
        assert_eq!(
            classify_prompt_error("HTTP 429 insufficient credits", Some(&billing)),
            TurnStopClass::ProviderBilling,
        );

        let resource_busy = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "resource_busy",
        });
        assert_eq!(
            classify_prompt_error("database is locked", Some(&resource_busy)),
            TurnStopClass::ResourceBusy,
        );
        assert_eq!(
            outcome_kind_for_stop(TurnStopClass::ResourceBusy),
            "runtime_resource_busy",
        );

        let unknown = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "some_future_class",
        });
        assert_eq!(
            classify_prompt_error(
                "provider rate limit 429 in /tmp/run-429/result",
                Some(&unknown)
            ),
            TurnStopClass::UnrecognizedTerminalClass,
            "present structured data must never fall through to prose, and a class \
             this build does not know must not read as a real generic throw",
        );
        assert_ne!(
            TurnStopClass::UnrecognizedTerminalClass.as_str(),
            TurnStopClass::GenericThrow.as_str()
        );

        let malformed = serde_json::json!({
            "schema": "harn.acp.prompt_error.v9",
            "terminalClass": "timeout",
        });
        assert_eq!(
            classify_prompt_error("anything", Some(&malformed)),
            TurnStopClass::GenericThrow,
            "data that does not decode at all still fails closed",
        );
    }

    /// Burin's managed spend pause is placed whether the bindings predate the
    /// class (it decodes as `Unrecognized`) or name it, and a neighbouring
    /// unknown class does not borrow it.
    #[test]
    fn managed_spend_pause_is_placed_on_old_and_new_bindings() {
        assert_eq!(
            turn_stop_class_for(&HarnAgentTerminalClass::from_wire("managed_spend_paused")),
            TurnStopClass::ManagedSpendPaused
        );
        assert_eq!(
            turn_stop_class_for(&HarnAgentTerminalClass::Unrecognized(
                "managed_spend_paused".into()
            )),
            TurnStopClass::ManagedSpendPaused
        );
        assert_eq!(
            turn_stop_class_for(&HarnAgentTerminalClass::from_wire("managed_spend_capped")),
            TurnStopClass::UnrecognizedTerminalClass
        );
    }

    /// Every generated class lands somewhere other than the unrecognized
    /// bucket; only the escape variant does. The match itself ends in a
    /// fallback so a new Harn class cannot break the build (harn#9368); this
    /// test is what makes the next repin place each new class deliberately.
    #[test]
    fn every_known_terminal_class_has_a_home() {
        for class in HarnAgentTerminalClass::KNOWN {
            assert_ne!(
                turn_stop_class_for(class),
                TurnStopClass::UnrecognizedTerminalClass,
                "{class} is a generated class and must map to a named stop class"
            );
        }
        assert_eq!(
            turn_stop_class_for(&HarnAgentTerminalClass::Unrecognized("x".into())),
            TurnStopClass::UnrecognizedTerminalClass
        );
    }

    #[test]
    fn content_policy_refusal_keeps_its_own_stop_class() {
        let class = turn_stop_class_for(&HarnAgentTerminalClass::ProviderContentPolicy);
        assert_eq!(class, TurnStopClass::ProviderContentPolicy);
        assert_eq!(class.as_str(), "provider_content_policy");
    }

    /// Every single-signature (real / representative) string classifies to the
    /// bucket both old classifiers already agreed on. See the surface crates'
    /// golden tests for the byte-identical notice / `outcome_kind` proofs.
    #[test]
    fn representative_single_signature_strings_classify_stably() {
        let cases: &[(&str, TurnStopClass)] = &[
            (
                "provider error: context_overflow",
                TurnStopClass::ContextOverflow,
            ),
            (
                "Thrown: Error [tool_rejected]: bridged builtin 'evaluate_burin_user_reminder_rules' \
                 exceeds execution policy; declare an explicit capability/tool surface instead \
                 --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/loop.harn:1822:46",
                TurnStopClass::ToolPolicyRejected,
            ),
            (
                "No LLM provider configured: missing API key",
                TurnStopClass::ProviderMisconfigured,
            ),
            (
                "unauthorized: invalid credential for model anthropic/claude",
                TurnStopClass::ProviderMisconfigured,
            ),
            (
                "provider error: 429 Too Many Requests: rate limit exceeded",
                TurnStopClass::RateLimited,
            ),
            (
                "the model request timed out after 120s",
                TurnStopClass::Timeout,
            ),
            (
                "error: Thrown: Runtime error: Host error (-32601): host bridge tool \
                 'evaluate_burin_user_reminder_rules' is not implemented by BurinHostResponder \
                 --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn:2536:46",
                TurnStopClass::HostBridgeUnimplemented,
            ),
            (
                "session/prompt error [-32000]: error: Thrown: agent_loop: tool_caller result \
                 missing `tool_name`",
                TurnStopClass::AgentLoopProtocolFailure,
            ),
            (
                "agent_loop: empty tool name in tool_caller result",
                TurnStopClass::AgentLoopProtocolFailure,
            ),
            (
                "Thrown: Error: failed to connect to provider",
                TurnStopClass::GenericThrow,
            ),
            ("harn binary not found on PATH", TurnStopClass::GenericThrow),
            (
                "engine exited: panic at runtime.rs:1",
                TurnStopClass::GenericThrow,
            ),
        ];
        for (raw, want) in cases {
            assert_eq!(classify_turn_stop(raw), *want, "input: {raw:?}");
        }
    }

    /// The reconciled latent bug. A provider misconfiguration surfaced THROUGH
    /// the agent loop matches BOTH the provider-config predicate and the generic
    /// `agent_loop:`/`session/prompt error` dispatch predicate. The old headless
    /// order matched the dispatch wrapper first and mislabeled it
    /// `tool_dispatch_failed`; the old interactive order matched the concrete
    /// provider cause first. The unified root-cause-first order resolves the
    /// collision to the concrete cause for BOTH surfaces.
    #[test]
    fn collision_resolves_to_concrete_root_cause_over_agent_loop_wrapper() {
        assert_eq!(
            classify_turn_stop(
                "session/prompt error [-32000]: Thrown: agent_loop: No LLM provider configured: \
                 missing API key"
            ),
            TurnStopClass::ProviderMisconfigured,
        );
        assert_eq!(
            classify_turn_stop("agent_loop: provider rate limit 429 exceeded"),
            TurnStopClass::RateLimited,
        );
        assert_eq!(
            classify_turn_stop("agent_loop: model request timed out"),
            TurnStopClass::Timeout,
        );
    }

    #[test]
    fn untyped_resource_prose_does_not_claim_harn_provenance() {
        assert_eq!(
            classify_turn_stop("candidate test failed because database is locked"),
            TurnStopClass::GenericThrow,
        );
        assert_eq!(
            classify_turn_stop("La base de datos esta bloqueada"),
            TurnStopClass::GenericThrow,
        );
    }

    fn tool_event(id: &str, status: &str, error_category: Option<&str>) -> ToolCallEvent {
        ToolCallEvent {
            tool_call_id: id.to_string(),
            tool_name: "read".to_string(),
            status: status.to_string(),
            event: "tool_call_update".to_string(),
            assistant_message_index: 0,
            raw_input: None,
            raw_output: None,
            error_category: error_category.map(str::to_string),
            mutation_status: None,
        }
    }

    #[test]
    fn incomplete_reason_summary_translates_terminal_codes_to_human_prose() {
        // The F3 dogfood case: a no-progress hard stop must read as a human
        // explanation, never the raw machine code or a host-request trace.
        let evidence = StopEvidence::default();
        let no_progress = incomplete_reason_summary("agent_terminal_policy_no_progress", &evidence);
        assert!(no_progress.contains("not making progress"));
        assert!(!no_progress.contains("agent_terminal"));
        assert!(!no_progress.contains("host/call"));
        assert!(!no_progress.contains("->"));

        assert!(
            incomplete_reason_summary("agent_terminal_thrash_hard_stop", &evidence)
                .contains("thrash loop")
        );
        assert!(
            incomplete_reason_summary("inactivity_timeout_no_response", &evidence).contains("idle")
        );
        assert!(incomplete_reason_summary("wall_clock_timeout", &evidence).contains("time limit"));
    }

    #[test]
    fn stop_summary_derives_answer_presence_from_typed_evidence() {
        let present = StopEvidence {
            answer_state: TurnAnswerState::from_text("A bounded answer."),
            ..StopEvidence::default()
        };
        let present_summary =
            incomplete_reason_summary("agent_terminal_policy_no_progress", &present);
        assert!(present_summary.contains("did produce an assistant response"));
        assert!(!present_summary.contains("No answer was produced"));

        let absent = StopEvidence {
            answer_state: TurnAnswerState::from_text("  \n"),
            ..StopEvidence::default()
        };
        let absent_summary =
            incomplete_reason_summary("agent_terminal_policy_no_progress", &absent);
        assert!(absent_summary.contains("No answer was produced this turn"));
        assert!(!absent_summary.contains("did produce an assistant response"));
    }

    #[test]
    fn a_timeout_before_the_first_model_call_is_not_described_as_a_silent_model() {
        // Only an explicit physical zero can establish that startup consumed the time.
        let never_reached = StopEvidence {
            model_reach: ModelReach::from_provider_requests(Some(0)),
            ..StopEvidence::default()
        };
        assert_eq!(never_reached.model_reach, ModelReach::NotReached);

        for reason in [
            "inactivity_timeout",
            "inactivity_timeout_no_response",
            "inactivity_timeout_with_terminal_status",
            "wall_clock_timeout",
        ] {
            let summary = incomplete_reason_summary(reason, &never_reached);
            assert!(
                summary.contains("before it ever called a model"),
                "{reason}: must say the model was never reached, got: {summary}"
            );
            // The exact words the old prose used to blame the agent with.
            assert!(
                !summary.contains("went idle"),
                "{reason}: must not describe an idle agent, got: {summary}"
            );
            assert!(
                !summary.contains("The agent ran past"),
                "{reason}: must not blame the agent for the time, got: {summary}"
            );
        }
    }

    #[test]
    fn a_timeout_after_a_model_call_keeps_the_agent_wording() {
        let reached = StopEvidence {
            model_reach: ModelReach::from_provider_requests(Some(1)),
            ..StopEvidence::default()
        };
        assert_eq!(reached.model_reach, ModelReach::Reached);
        assert!(incomplete_reason_summary("inactivity_timeout", &reached).contains("went idle"));
        assert!(incomplete_reason_summary("wall_clock_timeout", &reached)
            .contains("The agent ran past"));
    }

    #[test]
    fn a_surface_that_reports_no_counts_asserts_nothing_about_the_model() {
        let unknown = StopEvidence::default();
        assert_eq!(unknown.model_reach, ModelReach::Unknown);
        assert!(incomplete_reason_summary("wall_clock_timeout", &unknown).contains("time limit"));
        assert!(!incomplete_reason_summary("wall_clock_timeout", &unknown)
            .contains("before it ever called a model"));
    }

    #[test]
    fn a_ceiling_stop_says_so_in_the_transcript_without_internal_wording() {
        let evidence = StopEvidence::default();
        let summary = incomplete_reason_summary("agent_terminal_policy_budget", &evidence);
        assert_eq!(summary, "Stopped at a session limit.");
    }

    #[test]
    fn incomplete_reason_summary_humanizes_unknown_terminal_kinds() {
        // A terminal kind Harn adds later still degrades to prose with the kind
        // visible, not a raw dump.
        let evidence = StopEvidence::default();
        let summary = incomplete_reason_summary("agent_terminal_some_future_kind", &evidence);
        assert_eq!(
            summary,
            "The agent stopped before finishing this turn (internal reason: some future kind)."
        );

        // A bare/unknown non-terminal reason falls to the generic sentence.
        assert_eq!(
            incomplete_reason_summary("unknown_incomplete", &evidence),
            "The agent did not finish this turn."
        );
    }

    /// The bc#5347 regression. A run whose tool calls all parsed and ran must
    /// never be told its calls "were not being recognized" — the stall cause is
    /// read off the run, so a clean run reports a clean run.
    #[test]
    fn no_progress_prose_never_invents_a_parse_failure_that_did_not_happen() {
        let clean = StopEvidence::from_tool_call_events(&[
            tool_event("tc_1", "completed", None),
            tool_event("tc_2", "completed", None),
        ]);
        let summary = incomplete_reason_summary("agent_terminal_policy_no_progress", &clean);
        assert!(summary.contains("not making progress"), "{summary}");
        assert!(summary.contains("ran normally"), "{summary}");
        assert!(!summary.contains("recognized"), "{summary}");
        assert!(!summary.contains("could not be read"), "{summary}");

        // The thrash stop shares the stall-cause sentence, so it cannot drift
        // back to a fixed story either.
        let thrash = incomplete_reason_summary("agent_terminal_thrash_hard_stop", &clean);
        assert!(thrash.contains("thrash loop"), "{thrash}");
        assert!(thrash.contains("ran normally"), "{thrash}");
    }

    #[test]
    fn no_progress_prose_names_the_cause_the_evidence_supports() {
        let cause = |events: &[ToolCallEvent]| {
            incomplete_reason_summary(
                "agent_terminal_policy_no_progress",
                &StopEvidence::from_tool_call_events(events),
            )
        };

        // Harn reports an unresolved streaming candidate as a failure carrying
        // the `parse_aborted` category; older paths use a bare status.
        assert!(cause(&[
            tool_event("tc_1", "failed", Some("parse_aborted")),
            tool_event("tc_2", "parse_aborted", None),
        ])
        .contains("2 tool calls could not be read, so they never ran"));

        assert!(
            cause(&[tool_event("tc_1", "failed", Some("schema_validation"))]).contains(
                "One tool call was rejected because its arguments did not match the tool"
            )
        );

        assert!(
            cause(&[tool_event("tc_1", "failed", Some("rejected_loop"))])
                .contains("One tool call was skipped for repeating a call already made")
        );

        assert!(cause(&[
            tool_event("tc_1", "failed", Some("permission_denied")),
            tool_event("tc_2", "failed", Some("permission_denied")),
        ])
        .contains("2 tool calls were denied by the current permission policy"));

        // Host-side friction is narrated as friction around the agent, never as
        // the agent's own failure.
        let environment = cause(&[tool_event("tc_1", "failed", Some("host_bridge_error"))]);
        assert!(
            environment.contains("failed on the machinery around the agent"),
            "{environment}"
        );

        // An unclassified failure still reports honestly rather than guessing.
        assert!(cause(&[tool_event("tc_1", "failed", None)])
            .contains("One tool call ran and returned an error"));

        // A turn that never called a tool says exactly that.
        assert!(cause(&[]).contains("It never called a tool this turn"));
    }

    #[test]
    fn stop_evidence_counts_each_call_once_from_its_last_terminal_update() {
        let evidence = StopEvidence::from_tool_call_events(&[
            // The announcement and execution spellings of ONE call.
            tool_event("tool-tc_1", "pending", None),
            tool_event("tc_1", "in_progress", None),
            tool_event("tc_1", "completed", None),
            // A second call reports a terminal failure twice; the last wins.
            tool_event("tc_2", "failed", Some("network")),
            tool_event("tc_2", "failed", Some("permission_denied")),
            tool_event("tc_3", "failed", Some("timeout")),
        ]);
        assert_eq!(
            evidence,
            StopEvidence {
                completed: 1,
                failed: 2,
                denied: 1,
                environment: 1,
                ..StopEvidence::default()
            },
        );
    }

    /// A call the stop itself cut short says nothing about why the turn
    /// stalled, so it must not be reported as a tool failure the user should
    /// act on.
    #[test]
    fn stop_evidence_ignores_calls_the_stop_itself_cut_short() {
        let evidence = StopEvidence::from_tool_call_events(&[
            tool_event("tc_1", "completed", None),
            tool_event("tc_2", "failed", Some("abandoned_at_loop_exit")),
            tool_event("tc_3", "failed", Some("cancelled")),
        ]);
        assert_eq!(
            evidence,
            StopEvidence {
                completed: 1,
                ..StopEvidence::default()
            },
        );
        assert!(
            incomplete_reason_summary("agent_terminal_policy_no_progress", &evidence)
                .contains("ran normally"),
        );
    }
}

#[cfg(test)]
mod policy_stop_tests {
    use super::*;

    /// codex-backlog blocker 3: headless composes its `incomplete_reason` as a
    /// string and hands it to `incomplete_reason_summary`, so a policy stop was
    /// reaching `--print-json` as "internal reason: runtime error" while the
    /// interactive surface called it a policy decision. Both surfaces answer
    /// from one owner now.
    #[test]
    fn a_headless_composed_policy_stop_reason_is_not_called_a_runtime_error() {
        // Exactly what `terminal_outcome::terminal_incomplete_reason` builds
        // from the founder dogfood checkpoint.
        let composed = "agent_terminal_runtime_error [tool_policy_rejected]: The same \
                        non-retryable tool denial occurred twice consecutively.";
        let summary = incomplete_reason_summary(composed, &StopEvidence::default());
        assert!(
            summary.contains("denied by the permission policy"),
            "{summary}"
        );
        assert!(
            !summary.contains("internal reason"),
            "a policy stop must never be reported as an internal error: {summary}"
        );

        // The interactive surface's typed-checkpoint path agrees, minus the
        // remedy clause that needs the policy in force.
        let interactive = policy_stop_summary(
            &serde_json::json!({
                "kind": "runtime_error",
                "reason": "repeated_non_retryable_denial",
                "terminalClass": "tool_policy_rejected",
            }),
            false,
            PolicyStopSurface::Interactive,
        )
        .expect("a policy stop");
        assert!(
            interactive.starts_with(&summary),
            "{interactive} vs {summary}"
        );
    }

    /// The trust gate is reported as itself, with the control the surface has
    /// (#7868). Without the workspace fact the remedy points at the policy
    /// listing, so the trust clause is evidence-driven, not blanket.
    #[test]
    fn the_trust_gate_names_itself_and_the_control_each_surface_has() {
        let headless = policy_stop_remedy(true, PolicyStopSurface::Headless);
        assert!(headless.contains("--trust-workspace"), "{headless}");
        assert!(headless.contains("not the permission policy"), "{headless}");
        assert!(
            !headless.contains("/trust"),
            "slash commands are not a headless control"
        );

        let interactive = policy_stop_remedy(true, PolicyStopSurface::Interactive);
        assert!(interactive.contains("/trust"), "{interactive}");
        assert!(!interactive.contains("--trust-workspace"), "{interactive}");

        for surface in [PolicyStopSurface::Headless, PolicyStopSurface::Interactive] {
            let trusted = policy_stop_remedy(false, surface);
            assert!(
                !trusted.contains("trust"),
                "a trusted workspace must not blame trust: {trusted}"
            );
            assert!(trusted.contains("permissions list"), "{trusted}");
        }
    }

    /// The control: an unrelated terminal kind still reaches the kind switch, so
    /// the arm above is a classification and not a blanket rewrite.
    #[test]
    fn an_ordinary_terminal_kind_still_reaches_the_kind_switch() {
        let summary = incomplete_reason_summary(
            "agent_terminal_wall_clock_timeout",
            &StopEvidence::default(),
        );
        assert!(summary.contains("time limit"), "{summary}");
        assert!(!summary.contains("permission policy"), "{summary}");
    }
}
