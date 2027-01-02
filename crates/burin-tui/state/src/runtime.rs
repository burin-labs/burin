//! Agent runtime status — a light port that folds the run-state slice of
//! `tui/src/state/ui-state-store.ts` together with the cumulative usage / cost
//! counters from `tui/src/state/message-store.ts` and the agent mode from
//! `tui/src/state/config-store.ts`.
//!
//! The TS `UsageMetrics` / `SessionCostMetrics` carry a per-model rollup, a
//! bounded turn log, peak-context high-water marks, and a catalog-driven cost
//! computation. This light port keeps the cumulative scalar counters the
//! status bar reads (tokens, llm calls, tool calls, total cost) plus the agent
//! status, mode, and the single pending-question slot. Per-model rollups,
//! cost catalog lookup, and the turn ring belong to harn / a later slice.
//!
//! Parity notes / deviations from the TS source:
//! - [`AgentStatus`] combines the TS `isRunning` boolean with the
//!   awaiting-a-user-question state. In TS, "awaiting approval" is implicit:
//!   `pendingQuestion != null` while `isRunning` stays true and streaming
//!   stops. Here it is an explicit status so the renderer doesn't have to
//!   derive it from two fields.
//! - [`AgentMode`] mirrors the TS `AgentMode` union
//!   (`agent | plan | ask | architect`); the default is `Agent`.
//! - [`Usage`] sums tokens + call counts. `record_llm_call` mirrors
//!   `recordLLMCall`'s scalar accumulation (input/output tokens, llm call
//!   count, total cost, current/peak context). `record_tool_call` mirrors
//!   `recordToolCall`.
//! - The pending-question slot stores the question text + a kind tag; the TS
//!   `resolve` callback is a UI concern the app wires up, not store state.

use std::time::{Duration, Instant};

use crate::tool_vocabulary::activity_phrase;
use crate::{ContextTokenBreakdown, GuidanceResolution, InferenceSpeedSample};

/// How much of the progress-line phase fits before it is elided. Every
/// phrase in [`crate::tool_vocabulary`] is written to fit inside this, and
/// `every_registry_phrase_survives_the_progress_line_budget` fails if one
/// stops fitting: an elided phrase is the unreadable token bc#8753 is about.
pub const RUNNING_PHASE_MAX_CHARS: usize = 24;

/// What the agent loop is doing right now. Folds the TS `isRunning` /
/// `pendingQuestion` pair into one explicit status.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum AgentStatus {
    /// No turn in flight — the prompt is interactive.
    #[default]
    Idle,
    /// A turn is running (streaming, tool calls, …).
    Running,
    /// The agent paused on a user-facing question and is waiting on an answer.
    AwaitingApproval,
}

/// Conversation mode. Mirrors the TS `AgentMode` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum AgentMode {
    /// Full agent loop (the TS default).
    #[default]
    Agent,
    /// Plan-only mode.
    Plan,
    /// Read-only "ask" mode.
    Ask,
    /// Architect mode.
    Architect,
}

impl AgentMode {
    /// The canonical lowercase label, matching the TS `AgentMode` union values.
    /// Single source for the status line, the `/mode` notice, and any other
    /// place that renders a mode as text.
    pub fn as_str(self) -> &'static str {
        match self {
            AgentMode::Agent => "agent",
            AgentMode::Plan => "plan",
            AgentMode::Ask => "ask",
            AgentMode::Architect => "architect",
        }
    }

    /// This mode, unless `now` lets a turn do less or just as much. Agent
    /// changes files and runs commands, Plan and Architect read and plan, Ask
    /// only reads.
    pub fn or_stricter(self, now: Self) -> Self {
        let strictness = |mode| match mode {
            AgentMode::Agent => 0,
            AgentMode::Plan | AgentMode::Architect => 1,
            AgentMode::Ask => 2,
        };
        if strictness(self) > strictness(now) {
            self
        } else {
            now
        }
    }
}

/// A user-facing question the agent paused on. Light port of the TS
/// `PendingQuestion` (minus the `resolve` callback, which the app owns).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingQuestion {
    /// The prompt text shown to the user.
    pub question: String,
    /// Free-form kind tag (TS `type`), e.g. `"confirm"` / `"freeform"`.
    pub kind: String,
}

impl PendingQuestion {
    /// Construct a pending question.
    pub fn new(question: impl Into<String>, kind: impl Into<String>) -> Self {
        Self {
            question: question.into(),
            kind: kind.into(),
        }
    }
}

/// Header-facing snapshot of the active running turn.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunningHeader {
    /// Time elapsed since the current turn entered the running state.
    pub elapsed: Duration,
    /// Compact phase/tool label such as `run`, `edit`, `plan`, or `respond`.
    pub phase: Option<String>,
    /// Time since the last *observable* agent activity (a streamed chunk, a
    /// tool call, a phase change, or a usage-totals update). `None` until the
    /// first activity lands. Drives the long-running heartbeat (burin#1284): a
    /// growing quiet age is what distinguishes a silently-working run from a
    /// hung one — `elapsed` alone climbs identically in both cases.
    pub since_activity: Option<Duration>,
}

/// A spend figure and whether it is only a floor. Harn reports no total when a
/// call had no price, so the priced part is a lower bound, never the full cost.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Spent {
    pub usd: f64,
    pub is_floor: bool,
}

impl Spent {
    /// Words that lead a figure which is only a lower bound.
    pub fn prefix(self) -> &'static str {
        if self.is_floor {
            "at least "
        } else {
            ""
        }
    }
}

impl From<f64> for Spent {
    fn from(usd: f64) -> Self {
        Self {
            usd,
            is_floor: false,
        }
    }
}

/// Per-session spend ceilings (burin#1480). The cap is **configured** here and
/// handed to harn's `call_budget` primitive (`harn_vm::install_llm_cost_budget`
/// / `install_llm_token_budget`) at engine-spawn time — the client never
/// enforces it. This struct is just the client-side mirror used to render the
/// live HUD's "spend vs cap" progress and to seed the engine install. Either
/// dimension may be unset (no cap on that axis). Enforcement stays in harn;
/// the client renders + configures.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SpendLimits {
    /// Hard per-session USD ceiling. `None` means no cost cap.
    pub max_cost_usd: Option<f64>,
    /// Hard per-session token ceiling (input + output combined). `None` means
    /// no token cap.
    pub max_tokens: Option<u64>,
}

impl SpendLimits {
    /// True when neither dimension is capped (nothing to install / render).
    pub fn is_unset(&self) -> bool {
        self.max_cost_usd.is_none() && self.max_tokens.is_none()
    }

    /// Fraction of the cost cap consumed by `spent_usd`, clamped to `[0, 1]`.
    /// `None` when there is no cost cap. Used by the HUD gauge.
    pub fn cost_fraction(&self, spent_usd: f64) -> Option<f64> {
        self.max_cost_usd.and_then(|cap| {
            if cap > 0.0 {
                Some((spent_usd / cap).clamp(0.0, 1.0))
            } else {
                None
            }
        })
    }

    /// Fraction of the token cap consumed by `tokens`, clamped to `[0, 1]`.
    /// `None` when there is no token cap.
    pub fn token_fraction(&self, tokens: u64) -> Option<f64> {
        self.max_tokens.and_then(|cap| {
            if cap > 0 {
                Some((tokens as f64 / cap as f64).clamp(0.0, 1.0))
            } else {
                None
            }
        })
    }
}

/// Cumulative usage counters. A scalar subset of the TS `UsageMetrics`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Usage {
    /// Total input tokens across all LLM calls this session.
    pub input_tokens: u64,
    /// Total output tokens across all LLM calls this session.
    pub output_tokens: u64,
    /// Cache-read tokens across all LLM calls this session.
    pub cache_read_tokens: u64,
    /// Cache-write tokens across all LLM calls this session.
    pub cache_write_tokens: u64,
    /// Number of LLM calls.
    pub llm_calls: u64,
    /// Number of tool calls.
    pub tool_calls: u64,
    /// Input tokens of the most recent LLM call (TS `currentContextTokens`).
    pub current_context_tokens: u64,
    /// High-water mark of `current_context_tokens` (TS `peakContextTokens`).
    pub peak_context_tokens: u64,
}

/// Owned agent-runtime state. Held by the app and mutated via `&mut`.
#[derive(Clone, Debug, Default)]
pub struct RuntimeStore {
    status: AgentStatus,
    mode: AgentMode,
    running_started_at: Option<Instant>,
    running_phase: Option<String>,
    /// A review that is holding the turn open, and the words for it.
    ///
    /// The end-of-turn verifier and the completion judge each make their own
    /// provider call, which arrives as an ordinary iteration and relabels the
    /// phase `waiting for model` on top of the review's own label (bc#8747).
    /// Technically true, and useless: the turn is checking its own work, not
    /// waiting for a fresh answer. A held review label outranks the phase for
    /// as long as the review runs, so the more specific fact wins.
    review_hold: Option<String>,
    /// Instant of the most recent observable agent activity (burin#1284). Bumped
    /// by `note_activity` and the activity-recording transitions; read back as a
    /// quiet-age via [`RuntimeStore::running_header`] so the heartbeat can show a
    /// silently-working run is still alive. Cleared on idle / reset.
    last_activity_at: Option<Instant>,
    usage: Usage,
    /// [`Usage::llm_calls`] at the start of the active turn. The per-turn
    /// accumulator's completed-call count is added on top via
    /// [`RuntimeStore::sync_llm_counts_from_turn`].
    turn_llm_calls_baseline: u64,
    /// Session usage at the start of the active turn. Harn emits token/cache
    /// deltas per provider call, so the shared reducer first sums one turn and
    /// this baseline projects that turn total back into the session HUD.
    turn_usage_baseline: Usage,
    turn_spend_baseline: Spent,
    /// Session-cumulative provider-iteration *attempts* (`iteration_start`),
    /// including wedges that never emit `iteration_end`. Distinct from
    /// [`Usage::llm_calls`] so an incomplete attempt is visible (burin#3195).
    llm_call_attempts: u64,
    /// [`RuntimeStore::llm_call_attempts`] at the start of the active turn.
    turn_llm_call_attempts_baseline: u64,
    /// Session-cumulative wall clock across settled interactive turns, in ms.
    /// Persisted as `usage.totalDurationMs` so the portal can diff successive
    /// rollups into a span tree (burin#5343).
    session_wall_clock_ms: u64,
    /// Cumulative cost in USD this session (TS `SessionCostMetrics.totalCostUsd`).
    total_cost_usd: f64,
    /// True while a call without a price makes `total_cost_usd` a lower bound.
    cost_is_floor: bool,
    /// What a resumed session had spent before this engine process ran it, as
    /// Harn recorded it on the session row. Harn's live cost frames count only
    /// this process's calls, so the header adds them to this.
    prior_session_cost_usd: f64,
    /// Per-session spend ceilings (burin#1480). Configured locally, enforced by
    /// harn's `call_budget`. `None`-dimensions are uncapped.
    spend_limits: SpendLimits,
    /// Harn's latest speed measurement of a model call, live or settled.
    inference_speed: Option<InferenceSpeedSample>,
    /// Latest Harn-owned per-request context token breakdown, if the pinned
    /// runtime emits `harn.llm.context_token_breakdown.v1`.
    context_token_breakdown: Option<ContextTokenBreakdown>,
    guidance_resolution: Option<GuidanceResolution>,
    pending_question: Option<PendingQuestion>,
}

impl RuntimeStore {
    /// Create the default runtime state: idle, agent mode, zeroed counters.
    pub fn new() -> Self {
        Self::default()
    }

    /// Current agent status.
    pub fn status(&self) -> AgentStatus {
        self.status
    }

    /// Set the agent status directly. Mirrors `setRunning` / the implicit
    /// awaiting-approval transition.
    pub fn set_status(&mut self, status: AgentStatus) {
        self.set_status_at(status, Instant::now());
    }

    fn set_status_at(&mut self, status: AgentStatus, now: Instant) {
        if status == AgentStatus::Running {
            if self.running_started_at.is_none() {
                self.running_started_at = Some(now);
            }
            // Entering / re-entering the running state is itself activity, so the
            // heartbeat starts pulsing from a fresh, non-quiet baseline.
            self.last_activity_at = Some(now);
        }
        if status == AgentStatus::Idle {
            if self
                .inference_speed
                .as_ref()
                .is_some_and(|speed| !speed.is_final)
            {
                self.clear_inference_speed();
            }
            self.running_started_at = None;
            self.running_phase = None;
            self.review_hold = None;
            self.last_activity_at = None;
        }
        self.status = status;
    }

    /// Record that an observable agent activity just happened (burin#1284), at
    /// `now`. Bumps the heartbeat's last-activity instant so the quiet-age
    /// resets. Callers thread this from streamed message chunks and any other
    /// liveness signal that doesn't already route through a recording method.
    pub fn note_activity_at(&mut self, now: Instant) {
        self.last_activity_at = Some(now);
    }

    /// Record an observable agent activity at the current instant. Convenience
    /// wrapper over [`RuntimeStore::note_activity_at`].
    pub fn note_activity(&mut self) {
        self.note_activity_at(Instant::now());
    }

    /// Mark the turn as running and update the compact phase/tool label shown
    /// in the standard header.
    pub fn mark_running(&mut self, phase: Option<&str>) {
        self.set_status(AgentStatus::Running);
        self.set_running_phase(phase);
    }

    /// Override the running start instant. This keeps render tests and restored
    /// state projections deterministic without changing production timing.
    pub fn set_running_started_at(&mut self, started_at: Instant) {
        self.running_started_at = Some(started_at);
    }

    /// Update the compact phase label for the active turn from prose the
    /// caller already wrote in product words (`waiting for model`, `checking
    /// the work`). A phase change is an observable activity, so it also pulses
    /// the heartbeat (burin#1284).
    ///
    /// Pass a *tool name* to [`RuntimeStore::set_running_tool`] instead. The
    /// two are separate entry points because this one cannot tell them apart:
    /// a plain phrase like `list the files` contains a tool root and would be
    /// rewritten into the wrong sentence if it were looked up (bc#8753).
    pub fn set_running_phase(&mut self, phase: Option<&str>) {
        self.running_phase = phase.and_then(|text| normalize_running_phase(text, false));
        if self.status == AgentStatus::Running {
            self.last_activity_at = Some(Instant::now());
        }
    }

    /// Update the phase label from a runtime tool name. The name is resolved
    /// through [`crate::tool_vocabulary`] here, at the boundary that owns the
    /// shape, so no surface downstream ever sees `wait_command`.
    pub fn set_running_tool(&mut self, tool_name: &str) {
        self.running_phase = normalize_running_phase(tool_name, true);
        if self.status == AgentStatus::Running {
            self.last_activity_at = Some(Instant::now());
        }
    }

    /// Note that a review is holding the turn open, and what to call it. The
    /// label outranks the running phase until [`RuntimeStore::release_review`].
    pub fn hold_review(&mut self, label: &str) {
        self.review_hold = normalize_running_phase(label, false);
        if self.status == AgentStatus::Running {
            self.last_activity_at = Some(Instant::now());
        }
    }

    /// The review is done holding the turn. Also clears the running phase: a
    /// stale label outliving the review is the same false progress claim in
    /// the other direction.
    pub fn release_review(&mut self) {
        self.review_hold = None;
        self.running_phase = None;
    }

    /// Header-facing snapshot for the active running turn.
    pub fn running_header(&self, now: Instant) -> Option<RunningHeader> {
        if self.status != AgentStatus::Running {
            return None;
        }
        let started_at = self.running_started_at?;
        Some(RunningHeader {
            elapsed: now
                .checked_duration_since(started_at)
                .unwrap_or(Duration::ZERO),
            phase: self
                .review_hold
                .clone()
                .or_else(|| self.running_phase.clone()),
            since_activity: self
                .last_activity_at
                .map(|at| now.checked_duration_since(at).unwrap_or(Duration::ZERO)),
        })
    }

    /// Current conversation mode.
    pub fn mode(&self) -> AgentMode {
        self.mode
    }

    /// Set the conversation mode. Mirrors `setMode`.
    pub fn set_mode(&mut self, mode: AgentMode) {
        self.mode = mode;
    }

    /// Borrow the cumulative usage counters.
    pub fn usage(&self) -> &Usage {
        &self.usage
    }

    /// Latest Harn-owned per-request context token breakdown.
    pub fn context_token_breakdown(&self) -> Option<&ContextTokenBreakdown> {
        self.context_token_breakdown.as_ref()
    }

    /// Adopt the latest Harn-owned per-request context token breakdown.
    pub fn set_context_token_breakdown(&mut self, breakdown: ContextTokenBreakdown) {
        self.context_token_breakdown = Some(breakdown);
        self.note_activity();
    }

    pub fn guidance_resolution(&self) -> Option<&GuidanceResolution> {
        self.guidance_resolution.as_ref()
    }

    pub fn set_guidance_resolution(&mut self, resolution: GuidanceResolution) {
        self.guidance_resolution = Some(resolution);
        self.note_activity();
    }

    /// The previous request stops being current when the user changes models.
    pub fn clear_context_token_breakdown(&mut self) {
        self.context_token_breakdown = None;
    }

    /// Cumulative session cost in USD.
    pub fn total_cost_usd(&self) -> f64 {
        self.total_cost_usd
    }

    /// The session cost, marked when unpriced calls make it a lower bound.
    pub fn spent(&self) -> Spent {
        Spent {
            usd: self.total_cost_usd,
            is_floor: self.cost_is_floor,
        }
    }

    /// Record whether Harn's ledger could price every call in the run.
    pub fn set_cost_is_floor(&mut self, is_floor: bool) {
        self.cost_is_floor = is_floor;
    }

    /// Adopt the spend a resumed session carried in from earlier processes, so
    /// the header shows the whole session's cost rather than restarting at $0
    /// while Harn keeps charging the full amount against the session's cap.
    pub fn adopt_prior_session_cost_usd(&mut self, cost_usd: f64) {
        if !cost_usd.is_finite() || cost_usd <= 0.0 {
            return;
        }
        self.prior_session_cost_usd = cost_usd;
        self.total_cost_usd = self.total_cost_usd.max(cost_usd);
    }

    /// Record one LLM call. Mirrors `recordLLMCall`'s scalar accumulation:
    /// add input/output tokens, bump the call count, add cost, set the current
    /// context window to this call's input tokens, and lift the peak.
    pub fn record_llm_call(&mut self, input_tokens: u64, output_tokens: u64, cost_usd: f64) {
        self.record_llm_call_at(input_tokens, output_tokens, cost_usd, Instant::now());
    }

    /// [`RuntimeStore::record_llm_call`] against a caller-supplied instant, the
    /// same split as [`RuntimeStore::note_activity_at`]. A caller that owns the
    /// clock — a replay, or a test asserting the heartbeat pulsed — states the
    /// instant instead of reading one and comparing margins against it.
    pub fn record_llm_call_at(
        &mut self,
        input_tokens: u64,
        output_tokens: u64,
        cost_usd: f64,
        now: Instant,
    ) {
        self.usage.input_tokens += input_tokens;
        self.usage.output_tokens += output_tokens;
        self.usage.llm_calls += 1;
        self.usage.current_context_tokens = input_tokens;
        self.usage.peak_context_tokens = self.usage.peak_context_tokens.max(input_tokens);
        self.total_cost_usd += cost_usd;
        self.note_activity_at(now);
    }

    /// Record one tool call. Mirrors `recordToolCall`.
    pub fn record_tool_call(&mut self) {
        self.record_tool_call_at(Instant::now());
    }

    /// [`RuntimeStore::record_tool_call`] against a caller-supplied instant.
    pub fn record_tool_call_at(&mut self, now: Instant) {
        self.usage.tool_calls += 1;
        self.note_activity_at(now);
    }

    /// Snapshot session-cumulative LLM call counters as the baseline for a new
    /// turn. Call when the per-turn accumulator is reset so
    /// [`RuntimeStore::sync_llm_counts_from_turn`] can remap without double-
    /// counting across turns.
    pub fn begin_turn_usage(&mut self) {
        self.turn_usage_baseline = self.usage;
        self.turn_spend_baseline = self.spent();
        self.turn_llm_calls_baseline = self.usage.llm_calls;
        self.turn_llm_call_attempts_baseline = self.llm_call_attempts;
    }

    /// Adopt the shared top-level turn accumulator's call counts into the
    /// session-cumulative runtime counters. Sub-agent iterations never reach the
    /// accumulator, so syncing from it cannot inflate the parent rollup.
    pub fn sync_llm_counts_from_turn(&mut self, turn_llm_calls: u64, turn_attempts: u64) {
        let next_calls = self.turn_llm_calls_baseline.saturating_add(turn_llm_calls);
        let next_attempts = self
            .turn_llm_call_attempts_baseline
            .saturating_add(turn_attempts);
        let advanced = next_calls > self.usage.llm_calls || next_attempts > self.llm_call_attempts;
        self.usage.llm_calls = next_calls;
        self.llm_call_attempts = next_attempts;
        if advanced {
            self.note_activity();
        }
    }

    /// Session-cumulative provider-iteration attempts (including incomplete).
    pub fn llm_call_attempts(&self) -> u64 {
        self.llm_call_attempts
    }

    /// Add one settled turn's measured wall clock to the session total.
    pub fn record_turn_wall_clock_ms(&mut self, elapsed_ms: u64) {
        self.session_wall_clock_ms = self.session_wall_clock_ms.saturating_add(elapsed_ms);
    }

    /// Session-cumulative wall clock across settled interactive turns, in ms.
    pub fn session_wall_clock_ms(&self) -> u64 {
        self.session_wall_clock_ms
    }

    /// The configured per-session spend ceilings (burin#1480).
    pub fn spend_limits(&self) -> SpendLimits {
        self.spend_limits
    }

    /// Set the per-session spend ceilings. The client only stores these for the
    /// HUD + engine-install seed; harn's `call_budget` enforces the hard stop.
    pub fn set_spend_limits(&mut self, limits: SpendLimits) {
        self.spend_limits = limits;
    }

    /// Harn's latest speed measurement of a model call.
    pub fn inference_speed(&self) -> Option<&InferenceSpeedSample> {
        self.inference_speed.as_ref()
    }

    pub fn clear_inference_speed(&mut self) {
        self.inference_speed = None;
    }

    /// Adopt each update, including rate-less waits and failed-call endings,
    /// so the chip cannot keep presenting an obsolete live measurement.
    pub fn record_inference_speed(&mut self, sample: InferenceSpeedSample) {
        self.inference_speed = Some(sample);
    }

    /// Project the shared reducer's normalized turn usage into session totals.
    /// Token/cache values are turn-cumulative because Harn emits them per call;
    /// `cost_usd` is Harn's cumulative cost for this process, on top of any
    /// [`RuntimeStore::adopt_prior_session_cost_usd`]. Every dimension is
    /// guarded against stale or out-of-order frames.
    pub fn sync_usage_totals_from_turn(
        &mut self,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        cost_usd: f64,
    ) {
        // Only a *forward* move in any dimension counts as fresh activity — a
        // stale/duplicate event reporting equal-or-lower totals must not reset
        // the heartbeat's quiet age (mirrors the out-of-order guard below).
        let next_input = self
            .turn_usage_baseline
            .input_tokens
            .saturating_add(input_tokens);
        let next_output = self
            .turn_usage_baseline
            .output_tokens
            .saturating_add(output_tokens);
        let next_cache_read = self
            .turn_usage_baseline
            .cache_read_tokens
            .saturating_add(cache_read_tokens);
        let next_cache_write = self
            .turn_usage_baseline
            .cache_write_tokens
            .saturating_add(cache_write_tokens);
        let cost_usd = self.prior_session_cost_usd + cost_usd;
        let advanced = (cost_usd.is_finite() && cost_usd > self.total_cost_usd)
            || next_input > self.usage.input_tokens
            || next_output > self.usage.output_tokens
            || next_cache_read > self.usage.cache_read_tokens
            || next_cache_write > self.usage.cache_write_tokens;
        if cost_usd.is_finite() && cost_usd > self.total_cost_usd {
            self.total_cost_usd = cost_usd;
        }
        self.usage.input_tokens = self.usage.input_tokens.max(next_input);
        self.usage.output_tokens = self.usage.output_tokens.max(next_output);
        self.usage.cache_read_tokens = self.usage.cache_read_tokens.max(next_cache_read);
        self.usage.cache_write_tokens = self.usage.cache_write_tokens.max(next_cache_write);
        if advanced {
            self.note_activity();
        }
    }

    /// Project physical spend across all runs in the current turn. The baseline
    /// already includes prior turns and any cost loaded from a resumed session.
    pub fn sync_live_spend_from_turn(&mut self, spent: Spent) {
        let cost_usd = self.turn_spend_baseline.usd + spent.usd;
        if cost_usd.is_finite() && cost_usd > self.total_cost_usd {
            self.total_cost_usd = cost_usd;
            self.note_activity();
        }
        self.cost_is_floor = self.turn_spend_baseline.is_floor || spent.is_floor;
    }

    /// Total tokens (input + output) charged against the token cap. Mirrors
    /// harn's `@budget(llm_tokens)` accounting (combined in/out).
    pub fn total_tokens(&self) -> u64 {
        self.usage.input_tokens + self.usage.output_tokens
    }

    /// Cumulative input (prompt) tokens across all LLM calls this session.
    /// Surfaced separately from [`RuntimeStore::output_tokens`] so the spend HUD
    /// can show the live in/out split during a running turn.
    pub fn input_tokens(&self) -> u64 {
        self.usage.input_tokens
    }

    /// Cumulative output (completion) tokens across all LLM calls this session.
    /// The out half of the HUD's live in/out split.
    pub fn output_tokens(&self) -> u64 {
        self.usage.output_tokens
    }

    /// The pending question, if the agent is waiting on one.
    pub fn pending_question(&self) -> Option<&PendingQuestion> {
        self.pending_question.as_ref()
    }

    /// Ask a user-facing question: store it and flip status to
    /// [`AgentStatus::AwaitingApproval`]. Mirrors `setPendingQuestion(q)`.
    pub fn set_pending_question(&mut self, question: PendingQuestion) {
        self.pending_question = Some(question);
        self.status = AgentStatus::AwaitingApproval;
    }

    /// Resolve / clear the pending question and return to [`AgentStatus::Running`]
    /// (the turn continues after the answer). Mirrors `setPendingQuestion(null)`.
    /// Returns the resolved question, if any.
    pub fn clear_pending_question(&mut self) -> Option<PendingQuestion> {
        let resolved = self.pending_question.take();
        if resolved.is_some() {
            self.set_status(AgentStatus::Running);
        }
        resolved
    }

    /// Reset run-state + counters (mirrors the run-state portion of
    /// `resetUIStateStore`; cost survives `/clear` in TS, so callers that want
    /// to keep cost should avoid this and reset only `status`/`pending`).
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// Zero the session usage + cost counters without disturbing the selected
    /// model, mode, status, or spend limits.
    pub fn reset_usage(&mut self) {
        self.usage = Usage::default();
        self.turn_usage_baseline = Usage::default();
        self.turn_spend_baseline = Spent::default();
        self.turn_llm_calls_baseline = 0;
        self.llm_call_attempts = 0;
        self.turn_llm_call_attempts_baseline = 0;
        self.session_wall_clock_ms = 0;
        self.total_cost_usd = 0.0;
        self.cost_is_floor = false;
        self.prior_session_cost_usd = 0.0;
        self.context_token_breakdown = None;
        self.guidance_resolution = None;
    }
}

/// Capitalize the first character, leaving the rest of the string alone.
fn capitalize_first(text: &str) -> String {
    let mut out = text.to_string();
    if let Some(first) = out.get_mut(0..1) {
        first.make_ascii_uppercase();
    }
    out
}

/// Turn whatever the caller passed into the one sentence the progress line
/// shows. A tool name is resolved through the shared vocabulary; prose is left
/// as written, capitalized. Either way this is the boundary that owns the
/// shape, and no surface downstream re-derives it.
fn normalize_running_phase(phase: &str, is_tool_name: bool) -> Option<String> {
    let trimmed = phase.trim();
    if trimmed.is_empty() {
        return None;
    }

    // Prose is left as the caller wrote it, with one guard: a token wearing an
    // identifier's separators is an identifier whatever entry point it came
    // through, and it must never reach a person (bc#8753). Humanizing it here
    // makes that structural rather than a matter of every caller remembering
    // which setter to use.
    let spoken = if is_tool_name || trimmed.contains('_') {
        activity_phrase(trimmed)
    } else {
        capitalize_first(trimmed)
    };
    let mut label: String = spoken.chars().take(RUNNING_PHASE_MAX_CHARS).collect();
    if spoken.chars().count() > RUNNING_PHASE_MAX_CHARS {
        label.push('…');
    }
    Some(label)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_idle_agent_zeroed() {
        let store = RuntimeStore::new();
        assert_eq!(store.status(), AgentStatus::Idle);
        assert_eq!(store.mode(), AgentMode::Agent);
        assert_eq!(*store.usage(), Usage::default());
        assert_eq!(store.total_cost_usd(), 0.0);
        assert_eq!(store.pending_question(), None);
    }

    #[test]
    fn status_and_mode_transitions() {
        let mut store = RuntimeStore::new();
        store.set_status(AgentStatus::Running);
        assert_eq!(store.status(), AgentStatus::Running);
        store.set_mode(AgentMode::Plan);
        assert_eq!(store.mode(), AgentMode::Plan);
    }

    #[test]
    fn running_header_tracks_elapsed_phase_and_preserves_start() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        store.set_running_tool("run");

        let header = store
            .running_header(start + Duration::from_secs(87))
            .unwrap();
        assert_eq!(header.elapsed, Duration::from_secs(87));
        assert_eq!(header.phase, Some("Running a command".to_string()));
        // Activity was noted on entering Running (`set_status_at`), so the quiet
        // age tracks from `start` even though `set_running_phase` then re-bumps
        // it to ~now in this same thread — either way it is `Some` and bounded.
        assert!(header.since_activity.is_some());

        store.set_status_at(
            AgentStatus::AwaitingApproval,
            start + Duration::from_secs(90),
        );
        store.set_status_at(AgentStatus::Running, start + Duration::from_secs(120));
        assert_eq!(
            store
                .running_header(start + Duration::from_secs(121))
                .map(|header| header.elapsed),
            Some(Duration::from_secs(121))
        );
    }

    #[test]
    fn idle_clears_running_header() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        store.set_running_phase(Some("run"));
        store.set_status_at(AgentStatus::Idle, start + Duration::from_secs(1));

        assert_eq!(store.running_header(start + Duration::from_secs(2)), None);
    }

    #[test]
    fn heartbeat_quiet_age_grows_until_next_activity() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        // Pin a deterministic activity baseline at `start`.
        store.note_activity_at(start);

        // 45s of silence: the quiet age has grown to ~45s.
        let header = store
            .running_header(start + Duration::from_secs(45))
            .unwrap();
        assert_eq!(header.since_activity, Some(Duration::from_secs(45)));

        // A fresh activity at +50s resets the quiet age.
        store.note_activity_at(start + Duration::from_secs(50));
        let header = store
            .running_header(start + Duration::from_secs(53))
            .unwrap();
        assert_eq!(header.since_activity, Some(Duration::from_secs(3)));
    }

    #[test]
    fn heartbeat_quiet_age_clears_on_idle() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        store.note_activity_at(start);
        store.set_status_at(AgentStatus::Idle, start + Duration::from_secs(1));
        // Idle clears the running header entirely (no heartbeat off-turn).
        assert_eq!(store.running_header(start + Duration::from_secs(2)), None);
        // Re-running starts from a fresh, non-quiet baseline.
        store.set_status_at(AgentStatus::Running, start + Duration::from_secs(3));
        let header = store
            .running_header(start + Duration::from_secs(3))
            .unwrap();
        assert_eq!(header.since_activity, Some(Duration::ZERO));
    }

    #[test]
    fn recording_a_tool_or_llm_call_pulses_the_heartbeat() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        store.note_activity_at(start);
        // Both recorders refresh last-activity to the instant they were given,
        // so the quiet age reads exactly zero. Comparing a real clock read
        // against a wide margin would have passed for a recorder that pulsed
        // the heartbeat late as easily as for one that pulsed it at all.
        let pulse = start + Duration::from_secs(60);
        store.record_tool_call_at(pulse);
        let after_tool = store.running_header(pulse).unwrap();
        assert_eq!(after_tool.since_activity, Some(Duration::ZERO));

        let later = pulse + Duration::from_secs(60);
        store.record_llm_call_at(100, 20, 0.01, later);
        let after_llm = store.running_header(later).unwrap();
        assert_eq!(after_llm.since_activity, Some(Duration::ZERO));
    }

    #[test]
    fn stale_turn_usage_does_not_pulse_the_heartbeat() {
        let mut store = RuntimeStore::new();
        let start = Instant::now();
        store.set_status_at(AgentStatus::Running, start);
        store.begin_turn_usage();
        store.sync_usage_totals_from_turn(100, 40, 10, 5, 0.02);
        // Pin the baseline well in the past.
        store.note_activity_at(start);

        // A stale event reporting equal-or-lower totals is a no-op: the quiet
        // age keeps growing from the pinned baseline rather than resetting.
        store.sync_usage_totals_from_turn(100, 40, 10, 5, 0.02);
        let header = store
            .running_header(start + Duration::from_secs(30))
            .unwrap();
        assert_eq!(header.since_activity, Some(Duration::from_secs(30)));
    }

    #[test]
    fn running_phase_is_trimmed_and_bounded() {
        let mut store = RuntimeStore::new();
        store.set_running_phase(Some("  abcdefghijklmnopqrstuvwxyz  "));

        assert_eq!(
            store.running_phase.as_deref(),
            Some("Abcdefghijklmnopqrstuvwx…")
        );
        store.set_running_phase(Some("   "));
        assert_eq!(store.running_phase, None);
    }

    /// bc#8753: the progress line is where a person looks when they are not
    /// sure anything is happening, and the tool's wire identifier is the one
    /// thing they cannot read. Asserted on the live setter, not on the
    /// registry, so it covers the whole path a phase actually travels.
    #[test]
    fn the_progress_line_never_shows_a_runtime_identifier() {
        for name in [
            "wait_command",
            "run_command",
            "read_command_output",
            "get_file_outline",
            "book_test_flight",
        ] {
            let mut store = RuntimeStore::new();
            store.set_running_tool(name);
            let shown = store.running_phase.clone().unwrap();
            assert!(
                !shown.contains('_'),
                "{name} reached the person as {shown:?}"
            );
            assert_ne!(shown, name, "{name} reached the person unchanged");
        }
    }

    /// bc#8753, asserted over the closed set of phases the state machine can
    /// actually emit rather than over the registry. A new phase added as a
    /// state name instead of product prose fails here.
    #[test]
    fn every_phase_the_state_machine_emits_is_product_prose() {
        // Every literal passed to `set_running_phase` on the live paths:
        // the pre-token wait, both review stages, and the safety checkpoint.
        for phase in [
            "waiting for model",
            "running your tests",
            "checking the work",
            "running commit checks",
            "checkpoint",
        ] {
            let mut store = RuntimeStore::new();
            store.set_running_phase(Some(phase));
            let shown = store.running_phase.clone().unwrap();
            assert!(
                !shown.contains('_'),
                "{phase} reached the person as {shown:?}"
            );
            assert_eq!(
                shown,
                capitalize_first(phase),
                "product prose must survive the setter unchanged but capitalized"
            );
        }
        // The guard: prose that is actually an identifier is humanized rather
        // than passed through, whichever setter it came through.
        let mut store = RuntimeStore::new();
        store.set_running_phase(Some("verify_started"));
        assert_eq!(store.running_phase.as_deref(), Some("Verify started"));
    }

    /// bc#8747. The completion judge makes its own provider call, which lands
    /// as an ordinary iteration and used to relabel the line `waiting for
    /// model` on top of the judge's own label. The falsifier is the ordering:
    /// hold the review, then fire the iteration, and read the header.
    #[test]
    fn a_review_label_outranks_the_iteration_that_follows_it() {
        let start = Instant::now();
        let mut store = RuntimeStore::new();
        store.set_status_at(AgentStatus::Running, start);

        store.hold_review("checking the work");
        store.set_running_phase(Some("waiting for model"));
        assert_eq!(
            store.running_header(start).unwrap().phase.as_deref(),
            Some("Checking the work"),
            "the judge's own provider call must not relabel the judge"
        );

        store.release_review();
        assert_eq!(
            store.running_header(start).unwrap().phase,
            None,
            "a finished review must not leave a stale label behind"
        );
    }

    /// The registry and the progress line's width budget are two files, so a
    /// phrase can grow past the budget without either one noticing. An elided
    /// phrase is the defect, not a cosmetic issue, so this fails on the first
    /// phrase that stops fitting.
    #[test]
    fn every_registry_phrase_survives_the_progress_line_budget() {
        for name in [
            "wait_command",
            "wait_command_output",
            "poll_command",
            "read_command_output",
            "kill_command",
            "cancel_handle",
            "list_handles",
            "get_file_outline",
            "run_test",
            "inspect_test_results",
            "run_build_command",
            "manage_packages",
            "toolchain_facts",
            "git",
            "read_file",
            "write_file",
            "apply_patch",
            "search",
            "list_directory",
            "fetch",
            "run_command",
            "delete_file",
        ] {
            let phrase = crate::tool_vocabulary::activity_phrase(name);
            let mut store = RuntimeStore::new();
            store.set_running_tool(name);
            assert_eq!(
                store.running_phase.as_deref(),
                Some(phrase.as_str()),
                "{name}: {phrase:?} is longer than the {RUNNING_PHASE_MAX_CHARS}-column budget"
            );
        }
    }

    #[test]
    fn record_llm_call_accumulates_and_tracks_peak() {
        let mut store = RuntimeStore::new();
        store.record_llm_call(100, 20, 0.01);
        store.record_llm_call(60, 10, 0.005);
        let usage = store.usage();
        assert_eq!(usage.input_tokens, 160);
        assert_eq!(usage.output_tokens, 30);
        assert_eq!(usage.llm_calls, 2);
        // current tracks the most recent call; peak holds the high-water mark.
        assert_eq!(usage.current_context_tokens, 60);
        assert_eq!(usage.peak_context_tokens, 100);
        assert!((store.total_cost_usd() - 0.015).abs() < 1e-9);
    }

    #[test]
    fn record_tool_call_increments() {
        let mut store = RuntimeStore::new();
        store.record_tool_call();
        store.record_tool_call();
        assert_eq!(store.usage().tool_calls, 2);
    }

    #[test]
    fn pending_question_flips_status_and_resolves() {
        let mut store = RuntimeStore::new();
        store.set_status(AgentStatus::Running);
        store.set_pending_question(PendingQuestion::new("Proceed?", "confirm"));
        assert_eq!(store.status(), AgentStatus::AwaitingApproval);
        assert_eq!(
            store.pending_question().map(|q| q.question.as_str()),
            Some("Proceed?")
        );
        let resolved = store.clear_pending_question();
        assert_eq!(resolved, Some(PendingQuestion::new("Proceed?", "confirm")));
        assert_eq!(store.status(), AgentStatus::Running);
        assert_eq!(store.pending_question(), None);
    }

    #[test]
    fn spend_limits_fractions_clamp_and_handle_unset() {
        let unset = SpendLimits::default();
        assert!(unset.is_unset());
        assert_eq!(unset.cost_fraction(5.0), None);
        assert_eq!(unset.token_fraction(5), None);

        let limits = SpendLimits {
            max_cost_usd: Some(2.0),
            max_tokens: Some(1000),
        };
        assert!(!limits.is_unset());
        assert_eq!(limits.cost_fraction(0.5), Some(0.25));
        // Over the cap clamps to 1.0 rather than exceeding.
        assert_eq!(limits.cost_fraction(10.0), Some(1.0));
        assert_eq!(limits.token_fraction(500), Some(0.5));
        assert_eq!(limits.token_fraction(5000), Some(1.0));

        // A zero cap is treated as "no meaningful gauge" (avoids div-by-zero).
        let zero = SpendLimits {
            max_cost_usd: Some(0.0),
            max_tokens: Some(0),
        };
        assert_eq!(zero.cost_fraction(1.0), None);
        assert_eq!(zero.token_fraction(1), None);
    }

    #[test]
    fn sync_usage_totals_sums_turns_and_never_regresses() {
        let mut store = RuntimeStore::new();
        store.begin_turn_usage();
        store.sync_usage_totals_from_turn(100, 40, 10, 5, 0.02);
        assert!((store.total_cost_usd() - 0.02).abs() < 1e-9);
        assert_eq!(store.total_tokens(), 140);
        assert_eq!(store.usage().cache_read_tokens, 10);
        assert_eq!(store.usage().cache_write_tokens, 5);

        // A second provider call grows this turn's cumulative projection.
        store.sync_usage_totals_from_turn(260, 90, 30, 7, 0.05);
        assert!((store.total_cost_usd() - 0.05).abs() < 1e-9);
        assert_eq!(store.total_tokens(), 350);
        assert_eq!(store.usage().cache_read_tokens, 30);
        assert_eq!(store.usage().cache_write_tokens, 7);

        // A stale/partial event reporting *lower* totals must not regress the
        // gauge (out-of-order event guard).
        store.sync_usage_totals_from_turn(10, 5, 1, 1, 0.001);
        assert!((store.total_cost_usd() - 0.05).abs() < 1e-9);
        assert_eq!(store.total_tokens(), 350);
        assert_eq!(store.usage().cache_read_tokens, 30);
        assert_eq!(store.usage().cache_write_tokens, 7);

        // A new turn adds its normalized turn totals to the session baseline;
        // Harn's cumulative cost remains authoritative.
        store.begin_turn_usage();
        store.sync_usage_totals_from_turn(10, 5, 2, 1, 0.051);
        assert_eq!(store.total_tokens(), 365);
        assert_eq!(store.usage().cache_read_tokens, 32);
        assert_eq!(store.usage().cache_write_tokens, 8);
        assert!((store.total_cost_usd() - 0.051).abs() < 1e-9);
    }

    #[test]
    fn sync_llm_counts_from_turn_is_session_cumulative_across_turns() {
        let mut store = RuntimeStore::new();
        store.begin_turn_usage();
        store.sync_llm_counts_from_turn(2, 2);
        assert_eq!(store.usage().llm_calls, 2);
        assert_eq!(store.llm_call_attempts(), 2);

        // Next turn baselines at the prior session totals; a single completed
        // iteration (and one attempt) advances the rollup, not resets it.
        store.begin_turn_usage();
        store.sync_llm_counts_from_turn(1, 1);
        assert_eq!(store.usage().llm_calls, 3);
        assert_eq!(store.llm_call_attempts(), 3);

        // A wedge: attempt without a completed call.
        store.begin_turn_usage();
        store.sync_llm_counts_from_turn(0, 1);
        assert_eq!(store.usage().llm_calls, 3);
        assert_eq!(store.llm_call_attempts(), 4);
    }

    #[test]
    fn record_turn_wall_clock_ms_accumulates_session_duration() {
        let mut store = RuntimeStore::new();
        store.record_turn_wall_clock_ms(1_500);
        store.record_turn_wall_clock_ms(500);
        assert_eq!(store.session_wall_clock_ms(), 2_000);
        store.reset_usage();
        assert_eq!(store.session_wall_clock_ms(), 0);
        assert_eq!(store.llm_call_attempts(), 0);
    }

    #[test]
    fn reset_usage_zeroes_spend_but_keeps_model_and_mode() {
        let mut store = RuntimeStore::new();
        store.set_mode(AgentMode::Plan);
        store.sync_usage_totals_from_turn(15_000, 600, 200, 100, 0.03);
        assert_eq!(store.total_tokens(), 15_600);
        assert!(store.total_cost_usd() > 0.0);

        store.reset_usage();

        // The spend chip resets...
        assert_eq!(store.total_tokens(), 0);
        assert_eq!(store.usage(), &Usage::default());
        assert_eq!(store.total_cost_usd(), 0.0);
        // ...but the conversation's model/mode context is untouched.
        assert_eq!(store.mode(), AgentMode::Plan);

        // And the next turn's cumulative report repopulates it (the `.max()`
        // guard doesn't stick at zero once real totals arrive post-clear).
        store.sync_usage_totals_from_turn(15_000, 600, 200, 100, 0.03);
        assert_eq!(store.total_tokens(), 15_600);
    }

    #[test]
    fn set_spend_limits_round_trips() {
        let mut store = RuntimeStore::new();
        assert!(store.spend_limits().is_unset());
        let limits = SpendLimits {
            max_cost_usd: Some(1.5),
            max_tokens: None,
        };
        store.set_spend_limits(limits);
        assert_eq!(store.spend_limits(), limits);
    }

    #[test]
    fn clear_pending_question_when_none_is_noop() {
        let mut store = RuntimeStore::new();
        store.set_status(AgentStatus::Idle);
        assert_eq!(store.clear_pending_question(), None);
        // Status untouched when there was no question to resolve.
        assert_eq!(store.status(), AgentStatus::Idle);
    }
}
