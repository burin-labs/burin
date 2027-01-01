use super::*;
use serde_json::json;

/// Streaming reduction plus the prompt driver's routing and terminal state.
#[derive(Default, Debug)]
pub(super) struct DrainedPromptTurn {
    pub(super) acc: TurnAccumulator,
    pub(super) host_requests: Vec<HostRequestRecord>,
    pub(super) prompt_result: Option<Value>,
    /// The first turn result Harn answered `cancelled`. A prompt queued behind
    /// a stop then runs as its own turn and replaces `prompt_result`, so the
    /// stop is judged by this one.
    pub(super) cancelled_result: Option<Value>,
    pub(super) completed: bool,
    pub(super) incomplete_reason: Option<String>,
    /// A non-natural terminal observed after the turn already ended naturally.
    /// Recorded, never used to decide completion.
    pub(super) late_terminal: Option<String>,
    pub(super) budget_exhausted: Option<BudgetExhaustedStatus>,
    /// How many inactivity windows elapsed while a tool call the agent issued
    /// was still outstanding. Each one is a window the drain spent rather than
    /// a turn it ended, and carrying the count is what keeps the extension
    /// visible: a silently longer window and a quick one read the same.
    pub(super) tool_call_inactivity_extensions: u32,
    /// Whether the last frame showed the run moving, which restarts the limit.
    pub(super) last_frame_was_progress: bool,
    /// Calls to a model on this computer that have produced nothing yet.
    pub(super) local_calls_reading: std::collections::BTreeSet<String>,
}

impl DrainedPromptTurn {
    /// The result a stop is judged by: the turn Harn cancelled, else the run's.
    pub(super) fn stopped_turn_result(&self) -> Option<&Value> {
        self.cancelled_result
            .as_ref()
            .or(self.prompt_result.as_ref())
    }
}

impl std::ops::Deref for DrainedPromptTurn {
    type Target = TurnAccumulator;

    fn deref(&self) -> &Self::Target {
        &self.acc
    }
}

impl std::ops::DerefMut for DrainedPromptTurn {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.acc
    }
}

#[derive(Debug)]
pub(crate) struct PromptResponseError {
    pub session_id: Option<String>,
    pub code: i64,
    pub message: String,
    pub data: Option<Value>,
    pub partial_turn: Option<Box<AgentTurn>>,
    pub(super) pending_drained: Option<Box<DrainedPromptTurn>>,
}

impl std::fmt::Display for PromptResponseError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "session/prompt error [{}]: {}",
            self.code, self.message
        )
    }
}

impl std::error::Error for PromptResponseError {}

impl PromptResponseError {
    pub(super) fn from_drain(
        code: i64,
        message: String,
        data: Option<Value>,
        drained: DrainedPromptTurn,
    ) -> Self {
        Self {
            session_id: None,
            code,
            message,
            data,
            partial_turn: None,
            pending_drained: Some(Box::new(drained)),
        }
    }

    #[cfg(test)]
    pub(crate) fn with_partial_turn(
        code: i64,
        message: impl Into<String>,
        data: Option<Value>,
        partial_turn: AgentTurn,
    ) -> Self {
        Self {
            session_id: Some(partial_turn.session_id.clone()),
            code,
            message: message.into(),
            data,
            partial_turn: Some(Box::new(partial_turn)),
            pending_drained: None,
        }
    }
}

pub(super) struct AgentTurnContext {
    pub local_preview: bool,
    pub runtime_result: Option<Value>,
    pub resolved_flags: Option<Value>,
    pub feature_audit: Option<Value>,
    pub peer_coordination: Option<Value>,
    /// Harn's abandonment record for a convicted run (harn#7915), or `None`
    /// when the terminal policy did not convict this one.
    pub abandonment: Option<Value>,
    /// The product-written completion receipt for this run, or `None` when the
    /// completion gate never reached a decision.
    pub completion_receipt: Option<Value>,
    /// The turn's context-assembly census, or `None` when no turn published
    /// one. Carried on both the completed and the partial/error path: a field
    /// populated only on success reads as "no context was assembled" on every
    /// timed-out run, which is the false zero this receipt exists to remove.
    pub context_assembly: Option<Value>,
    /// The pipelines tree the run pinned, or `None` when it never reached the
    /// pin. Travels with the turn so a repinning process cannot report one
    /// tree while executing another. bc#8736.
    pub pipeline_root: Option<burin_tui_util::paths::PipelineRootProvenance>,
    pub control_requests: Vec<String>,
    /// `{ fired, unfired }` receipts for declared mid-run control events.
    pub control_events: Option<Value>,
    /// Every answer the host gave a permission request this turn, in order.
    /// Attached here so the completed, failed and timed-out paths all keep the
    /// reason a risky command was approved (bc#9634).
    pub permission_verdicts: Vec<Value>,
    pub session_id: String,
    pub session_projection: Option<burin_tui_engine::SessionRunRecordProjection>,
    pub session_mode_id: Option<String>,
    pub wall_clock_ms: u64,
    pub prompt_started_at: Option<std::time::Instant>,
}

pub(super) fn finish_agent_turn(
    mut drained: DrainedPromptTurn,
    context: AgentTurnContext,
) -> AgentTurn {
    super::host_request::attach_permission_verdicts(
        &mut drained.host_requests,
        context.permission_verdicts,
    );
    let assistant_text =
        assistant_text_for_turn(&drained.acc.assistant_text, context.runtime_result.as_ref());
    let physical_usage = drained.acc.live_usage_snapshot();
    let direct_physical_usage = drained.acc.live_direct_usage_snapshot();
    drained.acc.flush_assistant_message();
    drained
        .acc
        .finish_open_tool_call_events("turn ended without a terminal tool_call_update");
    let assistant_messages = assistant_messages_for_turn(
        &drained.acc.assistant_messages,
        &drained.acc.assistant_text,
        &assistant_text,
    );
    let provider_attempts = drained.acc.provider_attempts();
    let completed = crate::terminal_outcome::envelope_completed(
        drained.completed,
        context.completion_receipt.as_ref(),
    );
    let incomplete_reason = drained.incomplete_reason.or_else(|| {
        crate::terminal_outcome::completion_veto_reason(context.completion_receipt.as_ref())
            .map(str::to_string)
    });

    let startup_timing = context.prompt_started_at.map(|prompt| {
        let birth = harn_hostlib::process_liveness::process_start(std::process::id());
        json!({
            "clock": "os_process_start",
            "process_start_observed": birth.is_some(),
            "process_start_is_approximate": true,
            "native_clock_resolution_ns": birth.map(|birth| birth.resolution.as_nanos()),
            "prompt_process_elapsed_ms": birth.and_then(|birth| prompt.checked_duration_since(birth.instant)).map(|age| age.as_millis()),
            "cutoff_process_elapsed_ms": birth.map(|birth| birth.instant.elapsed().as_millis()),
        })
    });
    AgentTurn {
        local_preview: context.local_preview,
        assistant_text,
        assistant_messages,
        prompt_result: drained.prompt_result,
        runtime_result: context.runtime_result,
        resolved_flags: context.resolved_flags,
        feature_audit: context.feature_audit,
        peer_coordination: context.peer_coordination,
        abandonment: context.abandonment,
        completion_receipt: context.completion_receipt,
        context_assembly: context.context_assembly,
        pipeline_root: context.pipeline_root,
        tool_calls: drained.acc.tool_calls,
        tool_call_events: drained.acc.tool_call_events,
        pipeline_logs: drained.acc.pipeline_logs,
        pipeline_logs_dropped: drained.acc.pipeline_logs_dropped,
        stance_transitions: drained.acc.stance_transitions,
        skill_states: drained.acc.skill_states,
        session_goal_observations: drained.acc.session_goal_observations,
        host_requests: drained.host_requests,
        control_requests: context.control_requests,
        control_events: context.control_events,
        session_id: context.session_id,
        session_close: SessionCloseOutcome::Skipped,
        session_projection: context.session_projection,
        session_mode_id: context.session_mode_id,
        completed,
        incomplete_reason,
        late_terminal: drained.late_terminal,
        terminal_sealed_after_response: drained.acc.terminal_sealed_after_response,
        budget_exhausted: drained.budget_exhausted,
        tool_call_inactivity_extensions: drained.tool_call_inactivity_extensions,
        terminal_outcome: drained.acc.terminal_outcome,
        goal_outcome: drained.acc.goal_outcome,
        usage_totals: drained.acc.usage_totals,
        physical_usage,
        direct_physical_usage,
        usage_checkpoints: drained.acc.usage_checkpoints,
        llm_call_count: drained.acc.llm_call_count,
        iteration_attempts: drained.acc.iteration_attempts,
        inference_refusal: drained.acc.inference_refusal,
        key_rejection: drained.acc.key_rejection,
        provider_attempts,
        provider_call_attempts: drained.acc.physical_provider_call_attempts,
        delegated_usage: drained.acc.delegated_usage,
        wall_clock_ms: context.wall_clock_ms,
        ttft_ms: drained.acc.ttft_ms,
        phase_progress: drained.acc.phase_progress,
        phase_progress_dropped: drained.acc.phase_progress_dropped,
        first_provider_dispatch: drained.acc.first_provider_dispatch,
        startup_timing,
        workspace_index_preparation: None,
        compiler_wrapper_applications: None,
        inference_speeds: drained.acc.inference_speeds,
        escalation_receipt: drained.acc.escalation_receipt,
        authority_receipt: None,
        authority_receipt_path: None,
        sandbox_policy: None,
        build_preflight: None,
        python_environment_startup: None,
        spend_ceiling: None,
        environment_policy: None,
    }
}
