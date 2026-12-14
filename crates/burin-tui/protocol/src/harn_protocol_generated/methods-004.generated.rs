
/// The typed body of one `_harn/agentEvent` notification, discriminated by
/// its `kind`. The envelope's `sessionId` stays on [`HarnAgentEventParams`].
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum HarnAgentEventPayload {
    #[serde(rename = "agent_loop_stall_warning")]
    AgentLoopStallWarning(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "anchor_changed")]
    AnchorChanged(HarnAgentEventAnchorChanged),
    #[serde(rename = "boundary_failure")]
    BoundaryFailure(HarnAgentEventBoundaryFailure),
    #[serde(rename = "budget_circuit_breaker")]
    BudgetCircuitBreaker(HarnAgentEventBudgetCircuitBreaker),
    #[serde(rename = "budget_exhausted")]
    BudgetExhausted(HarnAgentEventBudgetExhausted),
    #[serde(rename = "cache_hit")]
    CacheHit(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "cache_miss")]
    CacheMiss(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "capability_gap")]
    CapabilityGap(HarnAgentEventCapabilityGap),
    #[serde(rename = "code_librarian_query_nl_fallback")]
    CodeLibrarianQueryNlFallback(HarnAgentEventCodeLibrarianQueryNlFallback),
    #[serde(rename = "composition_child_call")]
    CompositionChildCall(HarnAgentEventCompositionChildCall),
    #[serde(rename = "composition_child_result")]
    CompositionChildResult(HarnAgentEventCompositionChildResult),
    #[serde(rename = "composition_error")]
    CompositionError(HarnAgentEventCompositionError),
    #[serde(rename = "composition_finish")]
    CompositionFinish(HarnAgentEventCompositionFinish),
    #[serde(rename = "composition_start")]
    CompositionStart(HarnAgentEventCompositionStart),
    #[serde(rename = "control_outcome")]
    ControlOutcome(HarnAgentEventControlOutcome),
    #[serde(rename = "daemon_watchdog_tripped")]
    DaemonWatchdogTripped(HarnAgentEventDaemonWatchdogTripped),
    #[serde(rename = "feedback_injected")]
    FeedbackInjected(HarnAgentEventFeedbackInjected),
    #[serde(rename = "final_wrapup")]
    FinalWrapup(HarnAgentEventFinalWrapup),
    #[serde(rename = "host_attachment")]
    HostAttachment(HarnAgentEventHostAttachment),
    #[serde(rename = "host_tool_result")]
    HostToolResult(HarnAgentEventHostToolResult),
    #[serde(rename = "iteration_end")]
    IterationEnd(HarnAgentEventIterationEnd),
    #[serde(rename = "iteration_start")]
    IterationStart(HarnAgentEventIterationStart),
    #[serde(rename = "judge_decision")]
    JudgeDecision(HarnAgentEventJudgeDecision),
    #[serde(rename = "judge_started")]
    JudgeStarted(HarnAgentEventJudgeStarted),
    #[serde(rename = "llm_call_log")]
    LlmCallLog(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "llm_fallback_attempt")]
    LlmFallbackAttempt(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "llm_routing_decision")]
    LlmRoutingDecision(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "llm_shadow_diff")]
    LlmShadowDiff(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "loop_checkpoint")]
    LoopCheckpoint(HarnAgentEventLoopCheckpoint),
    #[serde(rename = "loop_control_decision")]
    LoopControlDecision(HarnAgentEventLoopControlDecision),
    #[serde(rename = "loop_stuck")]
    LoopStuck(HarnAgentEventLoopStuck),
    #[serde(rename = "mcp_auth_required")]
    McpAuthRequired(HarnAgentEventMcpAuthRequired),
    #[serde(rename = "mcp_catalog_changed")]
    McpCatalogChanged(HarnAgentEventMcpCatalogChanged),
    #[serde(rename = "mcp_notification")]
    McpNotification(HarnAgentEventMcpNotification),
    #[serde(rename = "missing_tool_call_verdict")]
    MissingToolCallVerdict(HarnAgentEventMissingToolCallVerdict),
    #[serde(rename = "model_job")]
    ModelJob(HarnAgentEventModelJob),
    #[serde(rename = "orchestration_decision")]
    OrchestrationDecision(HarnAgentEventOrchestrationDecision),
    #[serde(rename = "pack_thinking_stripped")]
    PackThinkingStripped(HarnAgentEventPackThinkingStripped),
    #[serde(rename = "progress_reported")]
    ProgressReported(HarnAgentEventProgressReported),
    #[serde(rename = "provider_usage")]
    ProviderUsage(HarnAgentEventProviderUsage),
    #[serde(rename = "purpose_label")]
    PurposeLabel(HarnAgentEventPurposeLabel),
    #[serde(rename = "repair_output_contract_applied")]
    RepairOutputContractApplied(HarnAgentEventRepairOutputContractApplied),
    #[serde(rename = "require_successful_tools_violation")]
    RequireSuccessfulToolsViolation(HarnAgentEventRequireSuccessfulToolsViolation),
    #[serde(rename = "reserved_terminal_verify")]
    ReservedTerminalVerify(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "self_consistency_tie")]
    SelfConsistencyTie(HarnAgentEventSelfConsistencyTie),
    #[serde(rename = "semantic_cache_hit")]
    SemanticCacheHit(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "semantic_cache_miss")]
    SemanticCacheMiss(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "session_closed")]
    SessionClosed(HarnAgentEventSessionClosed),
    #[serde(rename = "session_health")]
    SessionHealth(std::collections::BTreeMap<String, Value>),
    #[serde(rename = "step_judge_decision")]
    StepJudgeDecision(HarnAgentEventStepJudgeDecision),
    #[serde(rename = "subagent_join")]
    SubagentJoin(HarnAgentEventSubagentJoin),
    #[serde(rename = "subagent_stop")]
    SubagentStop(HarnAgentEventSubagentStop),
    #[serde(rename = "tool_batch_disposition")]
    ToolBatchDisposition(HarnAgentEventToolBatchDisposition),
    #[serde(rename = "tool_batch_proposal_resolution")]
    ToolBatchProposalResolutionEvent(HarnAgentEventToolBatchProposalResolutionEvent),
    #[serde(rename = "tool_call_audit")]
    ToolCallAudit(HarnAgentEventToolCallAudit),
    #[serde(rename = "tool_format_override")]
    ToolFormatOverride(HarnAgentEventToolFormatOverride),
    #[serde(rename = "turn_phase_changed")]
    TurnPhaseChanged(HarnAgentEventTurnPhaseChanged),
    #[serde(rename = "typed_checkpoint")]
    TypedCheckpoint(HarnAgentEventTypedCheckpoint),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnCrystallizationKind {
    Candidate,
    PlanOnly,
    Rejected,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnCrystallizationPromotionStatus {
    Blocked,
    NeedsApproval,
    Ready,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnCrystallizationReplayExpectation {
    Match,
    Drift,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnCrystallizationSegmentKind {
    Deterministic,
    Fuzzy,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationCandidateBundle {
    pub schema: String,
    pub schema_version: u64,
    pub generated_at: String,
    pub generator: HarnCrystallizationGenerator,
    pub kind: HarnCrystallizationKind,
    pub candidate_id: String,
    pub external_key: String,
    pub title: String,
    pub team: Option<String>,
    pub repo: Option<String>,
    pub risk_level: String,
    pub workflow: HarnCrystallizationWorkflowRef,
    pub source_trace_hashes: Vec<String>,
    pub source_traces: Vec<HarnCrystallizationSourceTrace>,
    pub deterministic_steps: Vec<HarnCrystallizationStep>,
    pub fuzzy_steps: Vec<HarnCrystallizationStep>,
    pub side_effects: Vec<HarnCrystallizationSideEffect>,
    pub capabilities: Vec<String>,
    pub required_secrets: Vec<String>,
    pub savings: HarnCrystallizationSavingsEstimate,
    pub shadow: HarnCrystallizationShadowRunReport,
    pub eval_pack: Option<HarnCrystallizationEvalPackRef>,
    pub skill: Option<HarnCrystallizationSkillRef>,
    pub fixtures: Vec<HarnCrystallizationFixtureRef>,
    pub promotion: HarnCrystallizationPromotion,
    pub redaction: HarnCrystallizationRedactionSummary,
    pub confidence: serde_json::Number,
    pub rejection_reasons: Vec<String>,
    pub warnings: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationEvalPackRef {
    pub path: String,
    pub link: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationFixtureRef {
    pub path: String,
    pub trace_id: String,
    pub source_hash: String,
    pub redacted: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationGenerator {
    pub tool: String,
    pub version: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationPromotion {
    pub owner: Option<String>,
    pub approver: Option<String>,
    pub author: Option<String>,
    pub rollout_policy: String,
    pub rollback_target: Option<String>,
    pub created_at: String,
    pub workflow_version: String,
    pub package_name: String,
    pub sample_count: u64,
    pub confidence: serde_json::Number,
    pub shadow_success_count: u64,
    pub shadow_failure_count: u64,
    pub divergence_history: Vec<HarnCrystallizationPromotionDivergenceRecord>,
    pub approval_history: Vec<HarnCrystallizationPromotionApprovalRecord>,
    pub criteria: HarnCrystallizationPromotionCriteria,
    pub estimated_time_token_savings: HarnCrystallizationSavingsEstimate,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationRedactionSummary {
    pub applied: bool,
    pub rules: Vec<String>,
    pub summary: String,
    pub fixture_count: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationSkillRef {
    pub path: String,
    pub gate_receipt_path: String,
    pub name: String,
    pub skill_candidate_id: String,
    pub workflow_candidate_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationSourceTrace {
    pub trace_id: String,
    pub source_hash: String,
    pub source_url: Option<String>,
    pub source_receipt_id: Option<String>,
    pub fixture_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationStep {
    pub index: u64,
    pub kind: String,
    pub name: String,
    pub segment: HarnCrystallizationSegmentKind,
    pub parameter_refs: Vec<String>,
    pub side_effects_known: bool,
    pub side_effects: Vec<HarnCrystallizationSideEffect>,
    pub capabilities: Vec<String>,
    pub required_secrets: Vec<String>,
    pub approval: Option<HarnCrystallizationApproval>,
    pub review_notes: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationWorkflowRef {
    pub path: String,
    pub name: String,
    pub package_name: String,
    pub package_version: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationApproval {
    pub prompt: Option<String>,
    pub approver: Option<String>,
    pub required: bool,
    pub boundary: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationSideEffect {
    pub kind: String,
    pub target: String,
    pub capability: Option<String>,
    pub mutation: Option<String>,
    pub metadata: std::collections::BTreeMap<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationPromotionApprovalRecord {
    pub actor: String,
    pub decision: String,
    pub recorded_at: String,
    pub reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationPromotionCriteria {
    pub min_examples: u64,
    pub min_confidence: serde_json::Number,
    pub requires_shadow_pass: bool,
    pub requires_no_rejections: bool,
    pub requires_human_approval: bool,
    pub approval_reason: Option<String>,
    pub status: HarnCrystallizationPromotionStatus,
    pub reasons: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationPromotionDivergenceRecord {
    pub trace_id: String,
    pub path: Option<String>,
    pub message: String,
    pub left: Value,
    pub right: Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationReplayDivergence {
    pub path: String,
    pub left: Value,
    pub right: Value,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationReplayOracleReport {
    pub name: String,
    pub expectation: HarnCrystallizationReplayExpectation,
    pub passed: bool,
    pub first_run_counts: HarnCrystallizationReplayTraceRunCounts,
    pub second_run_counts: HarnCrystallizationReplayTraceRunCounts,
    pub protocol_fixture_refs: Vec<String>,
    pub divergence: Option<HarnCrystallizationReplayDivergence>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationReplayTraceRunCounts {
    pub event_log_entries: u64,
    pub trigger_firings: u64,
    pub llm_interactions: u64,
    pub protocol_interactions: u64,
    pub approval_interactions: u64,
    pub effect_receipts: u64,
    pub persona_runtime_states: u64,
    pub agent_transcript_deltas: u64,
    pub final_artifacts: u64,
    pub policy_decisions: u64,
    pub channel_receipts: u64,
    pub lifecycle_receipts: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationSavingsEstimate {
    pub model_calls_avoided: i64,
    pub input_tokens_avoided: i64,
    pub output_tokens_avoided: i64,
    pub estimated_cost_usd_avoided: serde_json::Number,
    pub wall_ms_avoided: i64,
    pub cpu_runtime_cost_usd: serde_json::Number,
    pub remaining_model_calls: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationShadowRunReport {
    pub pass: bool,
    pub compared_traces: u64,
    pub failures: Vec<String>,
    pub traces: Vec<HarnCrystallizationShadowTraceResult>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnCrystallizationShadowTraceResult {
    pub trace_id: String,
    pub source_hash: String,
    pub pass: bool,
    pub details: Vec<String>,
    pub compared_receipts: u64,
    pub replay_oracle: Option<HarnCrystallizationReplayOracleReport>,
}
