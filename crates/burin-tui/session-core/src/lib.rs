//! Shared, UI-free turn-reduction policy for the Rust TUI (burin#3754).
//!
//! Both surfaces — the interactive `app` fold (`events.rs::apply_render_event`)
//! and the `headless` engine driver (`engine_driver.rs::handle_frame`) — walk
//! the SAME decoded [`RenderEvent`]/agent-event stream and compute the SAME
//! per-turn quantities. [`TurnAccumulator`] is the single pure reducer that owns
//! that policy: usage running-totals, the tool-call ledger (with the one correct
//! `tool-` announcement-prefix + id/name dedup, burin#2244), TTFT,
//! iteration/attempt counts, the escalation receipt, budget-exhausted
//! detection, read-only stance transitions, skill-load state, and the visible
//! assistant text.
//!
//! It is a Burin-side *client reduction* of already-decoded frames — it does NOT
//! re-implement any Harn orchestration. There is no I/O, no ratatui, and no
//! `App`/driver coupling here, so the fold is deterministic and unit-testable.
//! The presenters (the ratatui timeline view vs the headless JSON envelope in
//! `agent_turn_to_value`) stay divergent I/O shells layered on top.

use std::collections::{BTreeMap, HashMap, HashSet};

pub mod final_reply;
mod live_usage;
pub use live_usage::{observed_provider_requests, LiveUsageSnapshot};
mod prompt_terminal;
pub use prompt_terminal::{
    kind_decides_regardless_of_order, terminal_decides_turn, PromptTerminalReceipt,
};
mod reply_segments;
pub use final_reply::{
    assistant_messages_for_turn, assistant_text_for_turn, final_reply_needs_append,
};

mod policy_stop;
mod prompt_delivery;
pub use prompt_delivery::{DeliveryOutcome, PendingDelivery, PromptDeliveries};
pub mod stop_class;
mod stop_notice;
mod stop_notices_generated;
pub mod terminal_stop;
pub use stop_class::{
    classify_prompt_error, classify_turn_stop, incomplete_reason_summary,
    inference_refusal_summary, inference_route_refusal_summary, outcome_kind_for_stop,
    policy_stop_remedy, policy_stop_summary, reason_names_policy_stop, turn_stop_class_for,
    AbandonmentCause, AbandonmentEvidence, InferenceRefusalCause, ModelReach, PolicyStopSurface,
    StopEvidence, TurnAnswerState, TurnStopClass,
};
pub use stop_notice::{
    connection_failure_notice, key_rejected_notice, runtime_exit_notice, turn_stop_notice,
    BudgetCeiling, BudgetCeilingFacts, KeyRejectionProvider, TurnStopNotice,
};
pub use terminal_stop::TerminalStop;
mod work_done;
pub use work_done::WorkDone;

use burin_tui_protocol::{
    decode_agent_event, method, ACPInferenceSpeedUpdateMetaHarn, ACPTypedSessionUpdate,
    AgentEventInfo, BudgetExhaustedInfo, HarnAgentTerminalKind, HarnExtensionPayload,
    HostCheckProgress, IterationProviderError, LlmCallLogInfo, ProviderAttemptsInfo, RenderEvent,
    RunUsageInfo, SessionGoalObservation, ToolMutationStatus,
};
use burin_tui_util::{
    completion_control::{call_progress_visible_delta, call_progress_visible_text},
    secret_redaction::{redact_secrets_in_text, redact_secrets_in_value},
    skill_state::{
        merge_loaded_skill_state, merge_skill_states, snapshots_from_skill_state_checkpoint,
        SkillStateSnapshot,
    },
    usage_store::{cache_supported_from_event, UsageCheckpoint, UsageTotals},
};
use serde_json::{json, Map, Value};

const MAX_PIPELINE_LOGS_PER_TURN: usize = 256;
const MAX_PIPELINE_LOG_MESSAGE_CHARS: usize = 16 * 1024;
const MAX_PIPELINE_LOG_FIELDS_BYTES: usize = 32 * 1024;

/// Provider requests issued for the turn, including successful first
/// requests and retries. Harn owns the retry-reason classification; this type
/// is only the cross-surface aggregate projected by Burin's turn reducer.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct ProviderAttempts {
    pub total: u64,
    pub retries: u64,
    pub rate_limited: u64,
    pub empty_completion: u64,
    pub other: u64,
}

impl ProviderAttempts {
    pub fn to_value(self) -> Value {
        json!({
            "total": self.total,
            "retries": self.retries,
            "rate_limited": self.rate_limited,
            "empty_completion": self.empty_completion,
            "other": self.other,
        })
    }
}

/// One provider caller invocation recorded by Harn's logging middleware.
/// Route fields are the configured call options, not a serving identity.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ProviderCallAttempt {
    pub requested_provider: Option<String>,
    pub requested_model: Option<String>,
    pub status: Option<String>,
    pub iteration: Option<u64>,
    pub attempt: Option<u64>,
}

impl From<LlmCallLogInfo> for ProviderCallAttempt {
    fn from(call: LlmCallLogInfo) -> Self {
        Self {
            requested_provider: call.requested_provider,
            requested_model: call.requested_model,
            status: call.status,
            iteration: call.iteration,
            attempt: call.attempt,
        }
    }
}

impl ProviderCallAttempt {
    pub fn to_value(&self) -> Value {
        json!({
            "requested_provider": self.requested_provider,
            "requested_model": self.requested_model,
            "status": self.status,
            "iteration": self.iteration,
            "attempt": self.attempt,
        })
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
struct ProviderAttemptAggregate {
    retried_calls: u64,
    retries: u64,
    rate_limited: u64,
    empty_completion: u64,
    other: u64,
}

/// Normalize Harn's open-ended diagnostic level at the shared reduction seam.
/// Every product projection uses this vocabulary for filtering and display.
pub fn normalize_pipeline_log_level(level: &str) -> &'static str {
    match level.trim().to_ascii_lowercase().as_str() {
        "debug" => "debug",
        "warn" | "warning" => "warn",
        "error" => "error",
        _ => "info",
    }
}

pub fn pipeline_log_needs_attention(level: &str) -> bool {
    matches!(normalize_pipeline_log_level(level), "warn" | "error")
}

/// Compact canonical tool lifecycle evidence emitted by Harn's ACP stream.
/// The reducer normalizes known streaming-candidate churn before these events
/// enter the headless/UI rollup; the dedup lives on the
/// [`TurnAccumulator::tool_calls`] rollup (see [`tool_call_dedup_key`]).
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ToolCallEvent {
    pub tool_call_id: String,
    pub tool_name: String,
    pub status: String,
    pub event: String,
    /// Index of the assistant message emitted by the provider iteration that
    /// originated this call.
    pub assistant_message_index: usize,
    pub raw_input: Option<Value>,
    pub raw_output: Option<Value>,
    /// Harn's `ErrorCategory` for a failed call. `None` for a call that
    /// succeeded, or that failed before Harn classified it.
    pub error_category: Option<String>,
    /// Harn's account of whether the call changed the workspace.
    pub mutation_status: Option<ToolMutationStatus>,
}

impl ToolCallEvent {
    pub fn to_value(&self) -> Value {
        let mut value = Map::new();
        value.insert("tool_call_id".to_string(), json!(self.tool_call_id));
        value.insert("tool_name".to_string(), json!(self.tool_name));
        value.insert("status".to_string(), json!(self.status));
        value.insert("event".to_string(), json!(self.event));
        if let Some(raw_input) = &self.raw_input {
            value.insert("raw_input".to_string(), raw_input.clone());
        }
        if let Some(raw_output) = &self.raw_output {
            value.insert("raw_output".to_string(), raw_output.clone());
        }
        if let Some(error_category) = &self.error_category {
            value.insert("error_category".to_string(), json!(error_category));
        }
        Value::Object(value)
    }
}

/// One structured diagnostic emitted by a Harn pipeline through ACP. Payloads
/// are redacted and bounded when they enter the accumulator, before any UI,
/// JSON-envelope, or conversation-artifact projection can observe them.
#[derive(Clone, Debug, PartialEq)]
pub struct PipelineLogEvent {
    pub level: String,
    pub message: String,
    pub fields: Option<Value>,
}

impl PipelineLogEvent {
    pub fn to_value(&self) -> Value {
        let mut value = Map::new();
        value.insert("level".to_string(), json!(self.level));
        value.insert("message".to_string(), json!(self.message));
        if let Some(fields) = &self.fields {
            value.insert("fields".to_string(), fields.clone());
        }
        Value::Object(value)
    }
}

/// One decoded tool-call lifecycle frame as it arrives, before the reducer
/// resolves the call's name and dedup identity.
struct ToolCallFrame {
    tool_call_id: String,
    tool_name: Option<String>,
    status: String,
    raw_input: Option<Value>,
    raw_output: Option<Value>,
    error_category: Option<String>,
    mutation_status: Option<ToolMutationStatus>,
}

/// Compact read-only stance lifecycle evidence emitted by Harn's ACP stream.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct StanceTransitionEvent {
    pub phase: String,
    pub escape_tool: String,
    pub allowed_tools: Vec<String>,
    pub justification: Option<String>,
    pub consent: Option<String>,
    pub reason: Option<String>,
}

impl StanceTransitionEvent {
    pub fn to_value(&self) -> Value {
        let mut value = Map::new();
        value.insert("phase".to_string(), json!(self.phase));
        value.insert("escape_tool".to_string(), json!(self.escape_tool));
        value.insert("allowed_tools".to_string(), json!(self.allowed_tools));
        if let Some(justification) = &self.justification {
            value.insert("justification".to_string(), json!(justification));
        }
        if let Some(consent) = &self.consent {
            value.insert("consent".to_string(), json!(consent));
        }
        if let Some(reason) = &self.reason {
            value.insert("reason".to_string(), json!(reason));
        }
        Value::Object(value)
    }
}

/// Re-exported from the protocol crate, which owns the wire spelling. Kept
/// here because every reducer in this crate keys on it.
pub use burin_tui_protocol::tool_call_dedup_key;

/// Delegated children's usage, one entry per child session. A child's Harn
/// run ledger is cumulative, so the latest one replaces the last and sessions
/// sum; only the iteration count is tallied here.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct DelegatedUsage {
    sessions: HashMap<String, DelegatedSession>,
}

#[derive(Clone, Debug, Default, PartialEq)]
struct DelegatedSession {
    model: String,
    totals: UsageTotals,
    llm_calls: u64,
}

impl DelegatedUsage {
    fn record(&mut self, params: &Value, ledger: Option<RunUsageInfo>) {
        let session_id = params
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let session = self.sessions.entry(session_id.to_string()).or_default();
        if let Some(model) = iteration_info_string(params, "model") {
            session.model = model;
        }
        session.llm_calls = session.llm_calls.saturating_add(1);
        match ledger {
            Some(ledger) => session.totals = usage_totals_from_ledger(ledger),
            // The ledger is cumulative, so a missing one leaves what is recorded
            // as a floor: the child spent something this turn that nobody measured.
            None => session.totals.cost_is_floor = true,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.sessions.is_empty()
    }

    /// The models the children were asked to run on (requested, not serving identity).
    pub fn requested_models(&self) -> impl Iterator<Item = &str> {
        self.sessions
            .values()
            .map(|session| session.model.as_str())
            .filter(|model| !model.is_empty())
    }

    /// The children's summed cost, and whether any child had an unpriced call
    /// (so the sum is only a floor).
    pub fn cost_totals(&self) -> (f64, bool) {
        self.sessions
            .values()
            .fold((0.0, false), |(cost, floor), session| {
                (
                    cost + session.totals.cost_usd,
                    floor || session.totals.cost_is_floor,
                )
            })
    }

    /// Totals across children plus cost and calls per model. `cost_usd` is null
    /// when any child had an unpriced call; `known_cost_usd` is the priced floor.
    pub fn to_value(&self) -> Value {
        let mut totals = UsageTotals::default();
        let mut llm_calls = 0u64;
        let mut by_model: BTreeMap<String, (f64, bool, u64)> = BTreeMap::new();
        for session in self.sessions.values() {
            totals.input_tokens = totals
                .input_tokens
                .saturating_add(session.totals.input_tokens);
            totals.output_tokens = totals
                .output_tokens
                .saturating_add(session.totals.output_tokens);
            totals.cache_read_tokens = totals
                .cache_read_tokens
                .saturating_add(session.totals.cache_read_tokens);
            totals.cache_write_tokens = totals
                .cache_write_tokens
                .saturating_add(session.totals.cache_write_tokens);
            totals.cost_usd += session.totals.cost_usd;
            totals.cost_is_floor |= session.totals.cost_is_floor;
            llm_calls = llm_calls.saturating_add(session.llm_calls);
            let entry = by_model.entry(session.model.clone()).or_default();
            entry.0 += session.totals.cost_usd;
            entry.1 |= session.totals.cost_is_floor;
            entry.2 = entry.2.saturating_add(session.llm_calls);
        }
        let by_model: Map<String, Value> = by_model
            .into_iter()
            .map(|(model, (cost, is_floor, calls))| {
                (
                    model,
                    json!({
                        "cost_usd": (!is_floor).then_some(cost),
                        "known_cost_usd": cost,
                        "llm_calls": calls,
                    }),
                )
            })
            .collect();
        json!({
            "sessions": self.sessions.len(),
            "llm_calls": llm_calls,
            "input_tokens": totals.input_tokens,
            "output_tokens": totals.output_tokens,
            "cache_read_tokens": totals.cache_read_tokens,
            "cache_write_tokens": totals.cache_write_tokens,
            "cost_usd": (!totals.cost_is_floor).then_some(totals.cost_usd),
            "known_cost_usd": totals.cost_usd,
            "by_model": by_model,
        })
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
struct LiveSessionUsage {
    totals: UsageTotals,
    provider_calls: u64,
    usage_unknown_calls: Option<u64>,
    parent_session_id: String,
    lineage_known: bool,
    generation: u64,
}

/// One adoption point for Harn's run ledger, shared by the parent turn and
/// delegated children so a floor is marked the same way everywhere.
fn usage_totals_from_ledger(ledger: RunUsageInfo) -> UsageTotals {
    UsageTotals {
        input_tokens: ledger.input_tokens,
        output_tokens: ledger.output_tokens,
        cache_read_tokens: ledger.cache_read_tokens,
        cache_write_tokens: ledger.cache_write_tokens,
        cost_usd: if ledger.unpriced_calls > 0 {
            ledger.known_cost_usd
        } else {
            ledger.cost_usd.unwrap_or(ledger.known_cost_usd)
        },
        cost_is_floor: ledger.unpriced_calls > 0 || ledger.cost_usd.is_none(),
    }
}

/// Sub-agent / dispatch children run their agent loops under a
/// `sub_agent_session_` session namespace (harn `sub_agent_request`). Their
/// iteration and `budget_exhausted` events ride the SAME global
/// `_harn/agentEvent` stream as the top-level agent's, so the reducer must
/// distinguish them: a child's terminal exhaustion is its own business
/// (contained by the parent tool call, e.g. `agent_fanout`) and must never
/// terminate the parent turn or inflate its `llm_calls`. The top-level agent's
/// loop session id differs from the ACP session id, so we key off the ABSENCE
/// of the child namespace rather than id equality. A missing `sessionId`
/// (older event shape) is treated as top-level so a real terminal status is
/// never dropped.
fn agent_event_is_top_level(params: &Value) -> bool {
    session_is_top_level(params.get("sessionId").and_then(Value::as_str))
}

fn session_is_top_level(session_id: Option<&str>) -> bool {
    match session_id {
        Some(session_id) => !session_id.starts_with("sub_agent_session_"),
        None => true,
    }
}

fn is_placeholder_tool_name(tool_name: &str) -> bool {
    tool_name.trim().eq_ignore_ascii_case("tool_call")
}

fn is_terminal_tool_status(status: &str) -> bool {
    matches!(
        status.trim().to_ascii_lowercase().as_str(),
        "completed" | "failed" | "cancelled" | "canceled"
    )
}

/// What one applied event meant for the caller's turn loop. Pure data frames
/// are folded in place. Budget stops and portable permission activity are
/// surfaced because callers own stopping and durable local persistence.
#[derive(Clone, Debug, PartialEq)]
pub enum Reduction {
    /// The event was folded (or intentionally ignored); keep draining.
    Absorbed,
    /// A top-level `budget_exhausted` agent event landed.
    BudgetExhausted(Box<BudgetExhaustedInfo>),
    /// A value-free Harn permission decision is ready for local persistence.
    ToolPermissionActivity {
        activity: Box<burin_tui_protocol::HarnToolPermissionActivityRecord>,
    },
}

/// The pure per-turn reducer. Feed it each decoded [`RenderEvent`] via
/// [`TurnAccumulator::apply`]; read the accumulated quantities off the public
/// fields when the turn settles.
#[derive(Default, Debug)]
pub struct TurnAccumulator {
    /// Concatenated visible assistant text for the whole turn.
    pub assistant_text: String,
    /// A nonempty authoritative runtime reply observed before the next frame.
    has_runtime_final_reply: bool,
    /// Visible assistant text grouped by provider iteration (flushed at each
    /// `iteration_end` and once more when the turn settles).
    pub assistant_messages: Vec<String>,
    /// The open iteration's reply, assembled once from both channels.
    current_reply: reply_segments::ReplySegments,
    /// The text of the iterations already flushed.
    closed_assistant_text: String,
    /// Ordered UNIQUE tool-call names observed (deduped by
    /// [`tool_call_dedup_key`]).
    pub tool_calls: Vec<String>,
    /// Ordered normalized tool lifecycle events.
    pub tool_call_events: Vec<ToolCallEvent>,
    tool_call_seen_ids: HashSet<String>,
    tool_call_started_ids: HashSet<String>,
    tool_call_names_by_id: HashMap<String, String>,
    /// Ordered, redacted pipeline diagnostics retained for this turn.
    pub pipeline_logs: Vec<PipelineLogEvent>,
    /// Diagnostics omitted after [`MAX_PIPELINE_LOGS_PER_TURN`] was reached.
    pub pipeline_logs_dropped: u64,
    /// Producer-owned progress, including preparation that never reached a model.
    pub phase_progress: Vec<Value>,
    pub phase_progress_dropped: u64,
    /// First live provider observation, emitted after actual dispatch.
    pub first_provider_dispatch: Option<Value>,
    /// Ordered read-only stance lifecycle transitions observed.
    pub stance_transitions: Vec<StanceTransitionEvent>,
    /// Skill activation/load-state snapshots observed.
    pub skill_states: Vec<SkillStateSnapshot>,
    /// Ordered in-process objective observations. Only hashes cross the wire.
    pub session_goal_observations: Vec<SessionGoalObservation>,
    /// The run's token, cache and cost totals as Harn's provider ledger last
    /// reported them on `iteration_end`, shared by every Burin surface.
    pub usage_totals: UsageTotals,
    /// Cumulative usage snapshots captured at each completed provider
    /// iteration, with the caller-measured elapsed time for persistence.
    pub usage_checkpoints: Vec<UsageCheckpoint>,
    /// Count of `iteration_end` agent events, the completed loop calls. Not
    /// the ledger's `provider_call_count`, which also counts retried dispatches
    /// that [`Self::provider_attempts`] adds on top.
    pub llm_call_count: u64,
    /// The ledger's physical provider-call count at the last `iteration_end`.
    pub provider_calls: u64,
    /// Number of settled provider-usage events observed in this turn.
    pub provider_usage_events: u64,
    /// Samples of the project checks Burin ran on its own this turn, in order.
    pub host_check_progress: Vec<HostCheckProgress>,
    unattributed_provider_usage: bool,
    live_usage_runs: HashMap<(String, String), LiveSessionUsage>,
    live_usage_generation: u64,
    /// Usage of the earlier Harn runs this accumulator spans. Harn's ledger
    /// restarts at zero for each run, and a headless run that a steer or queued
    /// prompt extends holds several.
    prior_runs_usage: UsageTotals,
    prior_runs_provider_calls: u64,
    /// Count of `iteration_start` agent events — every iteration the loop
    /// OPENED, so a wedge after the pre-flight call still registers an attempt.
    pub iteration_attempts: u64,
    /// The model request the person's inference boundary refused, when one
    /// was. Harn's terminal folds that refusal into the permission-policy
    /// class, so this typed fact is what tells the two apart.
    pub inference_refusal: Option<IterationProviderError>,
    /// The turn's last model call whose provider refused the key. A terminal
    /// checkpoint names no provider, so a stop's notice takes it from here.
    pub key_rejection: Option<IterationProviderError>,
    provider_attempts: Option<ProviderAttemptAggregate>,
    /// Harn `llm_call_log` records prove that the provider caller was invoked,
    /// including failed calls that never emit `iteration_end`.
    pub provider_call_attempts: Vec<ProviderCallAttempt>,
    /// Every physical provider invocation in this turn, including delegated
    /// children. Headless accounting consumes this census; interactive turn
    /// metrics continue to consume the parent-only projection above.
    pub physical_provider_call_attempts: Vec<ProviderCallAttempt>,
    /// Usage of delegated children (parallel readers, verifier votes), which
    /// the parent-only totals above leave out.
    pub delegated_usage: DelegatedUsage,
    /// Time-to-first-token/action in ms (first model text OR dispatchable tool
    /// call), recorded once from the caller-supplied elapsed reading.
    pub ttft_ms: Option<u64>,
    /// Harn's settled speed measurement of each model call this turn.
    pub inference_speeds: Vec<ACPInferenceSpeedUpdateMetaHarn>,
    /// Latest `burin.escalation_receipt.v1` receipt (idempotent per session, so
    /// last-write-wins is correct).
    pub escalation_receipt: Option<Value>,
    /// Harn-owned typed terminal outcome. ACP's canonical `stopReason` cannot
    /// distinguish natural completion from a policy stop, so clients consume
    /// this producer-owned classification instead of re-deriving it.
    pub terminal_outcome: Option<Value>,
    /// Harn's goal assessment; a delivered turn never supplies a default verdict.
    pub goal_outcome: Option<Value>,
    /// Whether the terminal checkpoint arrived AFTER the agent had already
    /// produced a final response.
    ///
    /// Ordering is the only thing that separates "this terminal ended the turn"
    /// from "this terminal was sealed by something that happened after the turn
    /// was already over" — a stray retry or an empty actor call issued past the
    /// final report. The stop reason cannot: ACP reports `end_turn` for a policy
    /// stop too, which is why `terminal_outcome` exists at all.
    pub terminal_sealed_after_response: bool,
}

impl TurnAccumulator {
    fn adopt_run_usage(&mut self, ledger: RunUsageInfo) {
        self.usage_totals = self.prior_runs_usage.plus(usage_totals_from_ledger(ledger));
        self.provider_calls = self
            .prior_runs_provider_calls
            .saturating_add(ledger.provider_call_count);
    }

    fn record_live_provider_usage(
        &mut self,
        params: &Value,
        ledger: RunUsageInfo,
        run_id: String,
        parent_session_id: String,
        lineage_known: bool,
    ) {
        if params.get("replayed").and_then(Value::as_bool) == Some(true) {
            return;
        }
        self.provider_usage_events = self.provider_usage_events.saturating_add(1);
        let Some(session_id) = params
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
        else {
            self.unattributed_provider_usage = true;
            return;
        };
        if run_id.is_empty() {
            self.unattributed_provider_usage = true;
            return;
        }
        self.live_usage_runs.insert(
            (session_id.to_string(), run_id),
            LiveSessionUsage {
                totals: usage_totals_from_ledger(ledger),
                provider_calls: ledger.provider_call_count,
                usage_unknown_calls: ledger.usage_unknown_calls,
                parent_session_id,
                lineage_known,
                generation: self.live_usage_generation,
            },
        );
    }

    /// How many distinct tool calls have reached a terminal status
    /// (`completed`/`failed`/`cancelled`) so far this turn.
    ///
    /// This is the deterministic clock the headless control-event driver uses
    /// to place a mid-run stop or steer: the same mock transcript settles the
    /// same calls in the same order, so "after the second tool call" means the
    /// same point on every run. It counts *settled* calls, not started ones, so
    /// a control fires at a loop boundary Harn can actually observe rather than
    /// mid-dispatch. Deduped by `tool_call_id`, so the repeated
    /// `tool_call_update` frames a single call emits count once.
    pub fn settled_tool_call_count(&self) -> u64 {
        let mut settled: HashSet<&str> = HashSet::new();
        for event in &self.tool_call_events {
            if is_terminal_tool_status(&event.status) {
                settled.insert(event.tool_call_id.as_str());
            }
        }
        settled.len() as u64
    }

    /// Names of the tool calls the agent has started that have not reached a
    /// terminal status, in the order they were started.
    ///
    /// This is what lets a reader tell an agent that has gone silent from one
    /// whose request the host is still executing. A tool call in flight emits
    /// no frames while it runs, so a frame-gap watchdog sees the two the same
    /// way; the started-minus-settled set is the fact that separates them.
    /// Deduped by `tool_call_id` on the same key as the rollup, so the repeated
    /// `tool_call_update` frames one call emits count once.
    pub fn outstanding_tool_call_names(&self) -> Vec<String> {
        let mut terminal: HashSet<&str> = HashSet::new();
        for event in &self.tool_call_events {
            if is_terminal_tool_status(&event.status) {
                terminal.insert(tool_call_dedup_key(&event.tool_call_id));
            }
        }
        let mut seen: HashSet<&str> = HashSet::new();
        let mut outstanding = Vec::new();
        for event in &self.tool_call_events {
            let key = tool_call_dedup_key(&event.tool_call_id);
            if event.event != "tool_call" || terminal.contains(key) || !seen.insert(key) {
                continue;
            }
            outstanding.push(event.tool_name.clone());
        }
        outstanding
    }

    /// Whether at least one started tool call has not settled.
    pub fn has_outstanding_tool_call(&self) -> bool {
        !self.outstanding_tool_call_names().is_empty()
    }

    /// Return genuine provider-request totals when Harn reported at least one
    /// retry. Clean turns stay sparse; their request count is already equal to
    /// [`Self::llm_call_count`].
    pub fn provider_attempts(&self) -> Option<ProviderAttempts> {
        let aggregate = self.provider_attempts?;
        let logical_calls = self.llm_call_count.max(aggregate.retried_calls);
        Some(ProviderAttempts {
            total: logical_calls.saturating_add(aggregate.retries),
            retries: aggregate.retries,
            rate_limited: aggregate.rate_limited,
            empty_completion: aggregate.empty_completion,
            other: aggregate.other,
        })
    }

    /// Provider-call count for interactive/session usage projections. A loop
    /// iteration can begin before provider dispatch, so it is not an attempt
    /// witness. Prefer per-call logs when present, with retry receipts and
    /// completed calls as the compatibility floor.
    pub fn usage_llm_call_attempts(&self) -> u64 {
        self.provider_attempts()
            .map(|attempts| attempts.total)
            .unwrap_or(self.llm_call_count)
            .max(self.llm_call_count)
            .max(u64::try_from(self.provider_call_attempts.len()).unwrap_or(u64::MAX))
    }

    /// Harn opened another run inside this turn: its ledger restarts at zero,
    /// so later checkpoints add to what the earlier runs spent.
    pub fn begin_next_run(&mut self) {
        self.prior_runs_usage = self.usage_totals;
        self.prior_runs_provider_calls = self.provider_calls;
        self.live_usage_generation = self.live_usage_generation.saturating_add(1);
    }

    /// Adopt an active prompt's terminal metadata when no checkpoint supplied it.
    ///
    /// Call only after matching the response to the prompt this turn owns.
    /// Arbitrary response frames remain outside `apply`: other requests share
    /// the stream. An explicit checkpoint retains its authority and ordering.
    pub fn adopt_prompt_result(&mut self, result: &Value) -> Option<HarnAgentTerminalKind> {
        let mut receipt = self.prompt_terminal_receipt();
        let kind = receipt.adopt_prompt_result(result);
        self.terminal_outcome = receipt.terminal;
        self.goal_outcome = receipt.goal_outcome;
        self.terminal_sealed_after_response = receipt.sealed_after_response;
        kind
    }

    /// Retain only terminal authority when a locally stopped prompt still owes a response.
    pub fn prompt_terminal_receipt(&self) -> PromptTerminalReceipt {
        PromptTerminalReceipt {
            terminal: self.terminal_outcome.clone(),
            goal_outcome: self.goal_outcome.clone(),
            sealed_after_response: self.terminal_sealed_after_response,
            has_final_response: self.has_final_response(),
        }
    }

    /// Observe the host's normalized result slot without replacing streamed text.
    pub fn observe_runtime_reply(&mut self, reply: Option<&Value>) {
        self.has_runtime_final_reply |= !assistant_text_for_turn("", reply).trim().is_empty();
    }

    pub fn has_final_response(&self) -> bool {
        self.has_runtime_final_reply || !self.assistant_text.trim().is_empty()
    }

    /// Fold one decoded [`RenderEvent`] into the accumulator.
    ///
    /// `elapsed_ms` is the caller-measured milliseconds since the turn started
    /// (`None` when the caller does not measure it); progress samples retain it
    /// and the first TTFT-qualifying frame fixes TTFT. Keeping the clock reading on
    /// the boundary keeps this reducer pure and deterministic.
    pub fn apply(&mut self, event: RenderEvent, elapsed_ms: Option<u64>) -> Reduction {
        match event {
            RenderEvent::SessionUpdateOther {
                session_id,
                payload: HarnExtensionPayload::Typed(typed),
                ..
            } if matches!(typed.as_ref(), ACPTypedSessionUpdate::Progress(_)) => {
                if let ACPTypedSessionUpdate::Progress(progress) = *typed {
                    if progress.meta.harn.replayed != Some(true) {
                        if self.phase_progress.len() == MAX_PIPELINE_LOGS_PER_TURN {
                            self.phase_progress.remove(0);
                            self.phase_progress_dropped =
                                self.phase_progress_dropped.saturating_add(1);
                        }
                        self.phase_progress
                            .push(bound_diagnostic_fields(redact_secrets_in_value(&json!({
                                "prompt_elapsed_ms": elapsed_ms,
                                "session_id": session_id,
                                "progress": progress.meta.harn,
                            }))));
                    }
                }
            }
            RenderEvent::AgentMessageChunk { text, .. } if !text.trim().is_empty() => {
                self.current_reply.push_chunk(&text);
                self.after_assistant_text(elapsed_ms);
            }
            RenderEvent::SessionUpdateOther {
                session_id,
                payload: HarnExtensionPayload::Typed(typed),
                ..
            } if matches!(
                typed.as_ref(),
                ACPTypedSessionUpdate::InferenceSpeed(speed)
                    if speed.meta.harn.replayed != Some(true)
            ) =>
            {
                if let ACPTypedSessionUpdate::InferenceSpeed(speed) = *typed {
                    if !speed.meta.harn.is_final
                        && session_is_top_level(Some(&session_id))
                        && self.first_provider_dispatch.is_none()
                    {
                        self.first_provider_dispatch = Some(redact_secrets_in_value(&json!({
                            "prompt_elapsed_ms": elapsed_ms,
                            "session_id": session_id,
                            "call": speed.meta.harn,
                        })));
                    }
                    if speed.meta.harn.is_final {
                        self.inference_speeds.push(speed.meta.harn);
                    }
                }
            }
            RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                // The call's whole text replaces its segment; a delta is only
                // appended from a producer that sends no whole text.
                if let Some(visible) = call_progress_visible_text(&update) {
                    if !visible.text.trim().is_empty() {
                        self.current_reply
                            .set_call_text(visible.call_id, visible.text);
                        self.after_assistant_text(elapsed_ms);
                    }
                } else if let Some(delta) = call_progress_visible_delta(&update) {
                    if !delta.trim().is_empty() {
                        self.current_reply.push_call_delta(delta);
                        self.after_assistant_text(elapsed_ms);
                    }
                }
            }
            // Decode each Harn event once. Only the top-level agent's events
            // drive this turn's metrics.
            // Nested `sub_agent`/`dispatch` children emit iteration +
            // `budget_exhausted` events on the same global stream under a
            // `sub_agent_session_` namespace; acting on a child's exhaustion
            // here would abort the parent turn, and counting a child's
            // iterations would inflate `llm_calls`.
            RenderEvent::Notification { method: m, params } if m == method::HARN_AGENT_EVENT => {
                let top_level = agent_event_is_top_level(&params);
                match decode_agent_event(&params) {
                    // Permission history and physical calls include children.
                    Some(AgentEventInfo::ToolPermissionActivity { activity }) => {
                        return Reduction::ToolPermissionActivity {
                            activity: Box::new(activity),
                        };
                    }
                    Some(AgentEventInfo::LlmCallLog { call }) => {
                        let attempt: ProviderCallAttempt = call.into();
                        self.physical_provider_call_attempts.push(attempt.clone());
                        if top_level {
                            self.provider_call_attempts.push(attempt);
                        }
                    }
                    Some(AgentEventInfo::ProviderUsage {
                        run_usage,
                        run_id,
                        parent_session_id,
                        lineage_known,
                    }) => {
                        self.record_live_provider_usage(
                            &params,
                            run_usage,
                            run_id,
                            parent_session_id,
                            lineage_known,
                        );
                    }
                    Some(AgentEventInfo::IterationEnd { run_usage, .. }) if !top_level => {
                        self.delegated_usage.record(&params, run_usage);
                    }
                    _ if !top_level => {}
                    Some(AgentEventInfo::IterationStart { .. }) => {
                        self.iteration_attempts = self.iteration_attempts.saturating_add(1);
                    }
                    Some(AgentEventInfo::IterationEnd {
                        run_usage,
                        provider_error,
                    }) => {
                        if let Some(failure) = provider_error {
                            if failure.is_inference_boundary_refusal() {
                                self.inference_refusal = Some(failure);
                            } else if failure.is_key_rejection() {
                                self.key_rejection = Some(failure);
                            }
                        }
                        self.flush_assistant_message();
                        self.llm_call_count = self.llm_call_count.saturating_add(1);
                        // Harn's ledger is the only source of per-run usage. An
                        // event without one leaves the totals as they were
                        // rather than substituting a host-side sum.
                        if let Some(ledger) = run_usage {
                            self.adopt_run_usage(ledger);
                        }
                        self.usage_checkpoints.push(UsageCheckpoint {
                            totals: self.usage_totals,
                            provider: iteration_info_string(&params, "provider"),
                            model: iteration_info_string(&params, "model")
                                .or_else(|| iteration_info_string(&params, "model_id")),
                            serving_base_url: iteration_info_string(&params, "serving_base_url"),
                            inference_boundary_rule: iteration_info_string(
                                &params,
                                "inference_boundary_rule",
                            ),
                            cache_supported: cache_supported_from_event(&params),
                            llm_calls: self.llm_call_count,
                            provider_calls: self.provider_calls,
                            llm_call_attempts: self.usage_llm_call_attempts(),
                            tool_calls: u64::try_from(self.tool_calls.len()).unwrap_or(u64::MAX),
                            elapsed_ms: elapsed_ms.unwrap_or_default(),
                        });
                    }
                    Some(AgentEventInfo::BudgetExhausted(status)) => {
                        return Reduction::BudgetExhausted(Box::new(status));
                    }
                    Some(AgentEventInfo::EscalationReceipt { receipt }) => {
                        self.escalation_receipt = Some(receipt);
                    }
                    Some(AgentEventInfo::SkillState { checkpoint }) => {
                        merge_skill_states(
                            &mut self.skill_states,
                            snapshots_from_skill_state_checkpoint(&checkpoint),
                        );
                    }
                    Some(AgentEventInfo::SessionGoalObservation { observation }) => {
                        self.session_goal_observations.push(observation);
                    }
                    Some(AgentEventInfo::AgentTerminal {
                        terminal,
                        goal_outcome,
                    }) => {
                        // Record the ORDER, once, at the only place a terminal
                        // is captured. A later reader cannot recover it.
                        self.terminal_sealed_after_response = self.has_final_response();
                        self.terminal_outcome = Some(terminal);
                        self.goal_outcome = goal_outcome;
                    }
                    Some(AgentEventInfo::ProviderAttempts { attempts }) => {
                        self.record_provider_attempts(attempts);
                    }
                    Some(AgentEventInfo::HostCheckProgress { progress }) => {
                        self.host_check_progress.push(progress);
                    }
                    _ => {}
                }
            }
            RenderEvent::ToolCall {
                tool_call_id,
                tool_name,
                raw_input,
                ..
            } => {
                let recorded = self.record_tool_call_event(
                    ToolCallFrame {
                        tool_call_id,
                        tool_name: Some(tool_name),
                        status: "pending".to_string(),
                        raw_input,
                        raw_output: None,
                        error_category: None,
                        mutation_status: None,
                    },
                    "tool_call",
                );
                if recorded {
                    self.record_ttft(elapsed_ms);
                }
            }
            RenderEvent::ToolCallUpdate {
                tool_call_id,
                tool_name,
                status,
                raw_input,
                raw_output,
                error_category,
                mutation_status,
                ..
            } => {
                // A call Harn never dispatched is not a tool call of this turn:
                // it leaves no event, so stop evidence, transcripts and the
                // timeline agree that it did not happen.
                if burin_tui_protocol::tool_call_not_dispatched(raw_output.as_ref()) {
                    self.discard_tool_call(&tool_call_id);
                    return Reduction::Absorbed;
                }
                let recorded = self.record_tool_call_event(
                    ToolCallFrame {
                        tool_call_id,
                        tool_name,
                        status,
                        raw_input,
                        raw_output,
                        error_category,
                        mutation_status,
                    },
                    "tool_call_update",
                );
                if recorded {
                    self.record_ttft(elapsed_ms);
                }
            }
            RenderEvent::PipelineLog {
                level,
                message,
                fields,
                ..
            } => {
                self.record_pipeline_log(level, message, fields);
            }
            RenderEvent::StanceTransition {
                phase,
                escape_tool,
                allowed_tools,
                justification,
                consent,
                reason,
                ..
            } => {
                self.stance_transitions.push(StanceTransitionEvent {
                    phase,
                    escape_tool,
                    allowed_tools,
                    justification,
                    consent,
                    reason,
                });
            }
            RenderEvent::SkillActivated {
                name,
                iteration,
                reason,
                ..
            } => {
                merge_loaded_skill_state(
                    &mut self.skill_states,
                    name,
                    Some(iteration),
                    reason,
                    Vec::new(),
                );
            }
            RenderEvent::SkillScopeTools {
                name,
                allowed_tools,
                ..
            } => {
                merge_loaded_skill_state(&mut self.skill_states, name, None, None, allowed_tools);
            }
            // Everything else — terminal `Response`/`Error`, `EngineExited`,
            // `HostRequest` (all caller-routed), plus `Plan`/`WorkerUpdate`/
            // `SkillDeactivated`/thought chunks/unmodeled updates/non-agent
            // notifications — carries no per-turn metric here.
            _ => {}
        }
        Reduction::Absorbed
    }

    /// Fold a raw ACP frame string by decoding it first. Convenience for
    /// callers that do not need to inspect the decoded event themselves.
    pub fn apply_frame(&mut self, raw: &str, elapsed_ms: Option<u64>) -> Reduction {
        self.apply(burin_tui_protocol::decode_frame(raw), elapsed_ms)
    }

    /// Keep the turn-wide text equal to the flushed iterations plus the open
    /// one, after any change to the open iteration's reply.
    fn after_assistant_text(&mut self, elapsed_ms: Option<u64>) {
        self.record_ttft(elapsed_ms);
        self.assistant_text = format!(
            "{}{}",
            self.closed_assistant_text,
            self.current_reply.text()
        );
    }

    fn record_provider_attempts(&mut self, attempts: ProviderAttemptsInfo) {
        let retries = attempts.total.saturating_sub(1);
        if retries == 0 {
            return;
        }
        let aggregate = self
            .provider_attempts
            .get_or_insert_with(ProviderAttemptAggregate::default);
        aggregate.retried_calls = aggregate.retried_calls.saturating_add(1);
        aggregate.retries = aggregate.retries.saturating_add(retries);
        aggregate.rate_limited = aggregate.rate_limited.saturating_add(attempts.rate_limited);
        aggregate.empty_completion = aggregate
            .empty_completion
            .saturating_add(attempts.empty_completion);
        aggregate.other = aggregate.other.saturating_add(attempts.other);
    }

    fn record_pipeline_log(&mut self, level: String, message: String, fields: Option<Value>) {
        if self.pipeline_logs.len() >= MAX_PIPELINE_LOGS_PER_TURN {
            self.pipeline_logs_dropped = self.pipeline_logs_dropped.saturating_add(1);
            return;
        }
        let level = normalize_pipeline_log_level(&level).to_string();
        let message = truncate_chars(
            redact_secrets_in_text(&message),
            MAX_PIPELINE_LOG_MESSAGE_CHARS,
        );
        let fields = fields
            .as_ref()
            .map(redact_secrets_in_value)
            .map(bound_diagnostic_fields);
        self.pipeline_logs.push(PipelineLogEvent {
            level,
            message,
            fields,
        });
    }

    /// Close out the current provider-iteration message group. Called on each
    /// `iteration_end` and once more by the caller when the turn settles.
    pub fn flush_assistant_message(&mut self) {
        let message = self.current_reply.text();
        self.current_reply.clear();
        if !message.trim().is_empty() {
            self.closed_assistant_text.push_str(&message);
            self.assistant_messages.push(message);
        }
    }

    /// Append deterministic terminal updates for any started tool lifecycle
    /// that never emitted a terminal `tool_call_update` before the turn settled.
    /// This keeps headless/portal consumers from rendering permanent in-flight
    /// tool rows when the wire stream lost the terminal update.
    pub fn finish_open_tool_call_events(&mut self, reason: &str) {
        let mut started = Vec::new();
        let mut terminal = HashSet::new();
        let mut seen_started = HashSet::new();
        for event in &self.tool_call_events {
            let key = tool_call_dedup_key(&event.tool_call_id).to_string();
            if is_terminal_tool_status(&event.status) {
                terminal.insert(key.clone());
            }
            if event.event == "tool_call" && seen_started.insert(key) {
                started.push((
                    event.tool_call_id.clone(),
                    event.tool_name.clone(),
                    event.assistant_message_index,
                    event.raw_input.clone(),
                ));
            }
        }
        for (tool_call_id, tool_name, assistant_message_index, raw_input) in started {
            if terminal.contains(tool_call_dedup_key(&tool_call_id)) {
                continue;
            }
            self.tool_call_events.push(ToolCallEvent {
                tool_call_id,
                tool_name,
                status: "failed".to_string(),
                event: "tool_call_update".to_string(),
                assistant_message_index,
                raw_input,
                raw_output: Some(json!({ "text": reason })),
                // Harn's own name for a call the loop left in flight. Stamping
                // it keeps a lost terminal update out of the failure causes a
                // stop explanation reports (bc#5347).
                error_category: Some(work_done::ABANDONED_AT_LOOP_EXIT.to_string()),
                mutation_status: Some(ToolMutationStatus::Unknown),
            });
        }
    }

    /// Forget every event of one call, and its name when no other event keeps
    /// it. `tool_calls` lists names in first-seen order, so it is rebuilt
    /// from the remaining events rather than edited in place.
    fn discard_tool_call(&mut self, tool_call_id: &str) {
        let key = tool_call_dedup_key(tool_call_id).to_string();
        self.tool_call_events
            .retain(|event| tool_call_dedup_key(&event.tool_call_id) != key);
        self.tool_call_seen_ids.remove(&key);
        self.tool_call_started_ids.remove(&key);
        self.tool_call_names_by_id.remove(&key);
        let mut seen = std::collections::HashSet::new();
        self.tool_calls = self
            .tool_call_events
            .iter()
            .filter(|event| seen.insert(tool_call_dedup_key(&event.tool_call_id).to_string()))
            .map(|event| event.tool_name.clone())
            .collect();
    }

    fn record_tool_call_event(&mut self, frame: ToolCallFrame, event: &'static str) -> bool {
        let ToolCallFrame {
            tool_call_id,
            tool_name,
            status,
            raw_input,
            raw_output,
            error_category,
            mutation_status,
        } = frame;
        if tool_call_id.trim().is_empty() {
            return false;
        }
        let dedup_key = tool_call_dedup_key(&tool_call_id).to_string();
        let resolved_name = tool_name
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(str::to_string)
            .or_else(|| self.tool_call_names_by_id.get(&dedup_key).cloned());
        let Some(tool_name) = resolved_name else {
            return false;
        };
        if is_placeholder_tool_name(&tool_name) {
            return false;
        }

        let event = if event == "tool_call_update"
            && status == "pending"
            && !self.tool_call_started_ids.contains(&dedup_key)
        {
            "tool_call"
        } else {
            event
        };
        if event == "tool_call" && !self.tool_call_started_ids.insert(dedup_key.clone()) {
            return false;
        }

        self.tool_call_names_by_id
            .entry(dedup_key.clone())
            .or_insert_with(|| tool_name.clone());
        if self.tool_call_seen_ids.insert(dedup_key) {
            self.tool_calls.push(tool_name.clone());
        }
        self.tool_call_events.push(ToolCallEvent {
            tool_call_id,
            tool_name,
            status,
            event: event.to_string(),
            assistant_message_index: self.assistant_messages.len(),
            raw_input,
            raw_output,
            error_category,
            mutation_status,
        });
        true
    }

    /// Record TTFT the first time a qualifying frame arrives. A no-op on
    /// subsequent calls or when the caller supplied no elapsed reading.
    fn record_ttft(&mut self, elapsed_ms: Option<u64>) {
        if self.ttft_ms.is_some() {
            return;
        }
        if let Some(ms) = elapsed_ms {
            self.ttft_ms = Some(ms);
        }
    }
}

fn truncate_chars(mut text: String, max_chars: usize) -> String {
    if let Some((byte_index, _)) = text.char_indices().nth(max_chars) {
        text.truncate(byte_index);
    }
    text
}

fn bound_diagnostic_fields(fields: Value) -> Value {
    let encoded_bytes = serde_json::to_vec(&fields).map_or(0, |encoded| encoded.len());
    if encoded_bytes <= MAX_PIPELINE_LOG_FIELDS_BYTES {
        fields
    } else {
        json!({
            "truncated": true,
            "original_bytes": encoded_bytes,
        })
    }
}

fn iteration_info_string(params: &Value, key: &str) -> Option<String> {
    params
        .get("iterationInfo")
        .and_then(|info| info.get(key))
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .map(str::to_string)
}

#[cfg(test)]
mod phase_progress_tests;
#[cfg(test)]
mod tests;
