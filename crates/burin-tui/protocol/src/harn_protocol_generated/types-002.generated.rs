
/// User decision returned to an ACP permission request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "outcome", rename_all = "snake_case")]
pub enum ACPPermissionOutcome {
    Selected {
        #[serde(rename = "optionId")]
        option_id: String,
    },
    Cancelled,
}

/// Result envelope for an ACP `session/request_permission` client request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSessionRequestPermissionResult {
    pub outcome: ACPPermissionOutcome,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// Harn agent-event discriminator.
///
/// Unknown values remain lossless so older clients can ignore newly added
/// events while still proxying or recording the original notification.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum HarnAgentEventKind {
    AgentLoopStallWarning,
    AnchorChanged,
    BoundaryFailure,
    BudgetCircuitBreaker,
    BudgetExhausted,
    CacheHit,
    CacheMiss,
    CapabilityGap,
    CodeLibrarianQueryNlFallback,
    CompositionChildCall,
    CompositionChildResult,
    CompositionError,
    CompositionFinish,
    CompositionStart,
    ControlOutcome,
    DaemonWatchdogTripped,
    FeedbackInjected,
    FinalWrapup,
    HostAttachment,
    HostToolResult,
    IterationEnd,
    IterationStart,
    JudgeDecision,
    JudgeStarted,
    LlmCallLog,
    LlmFallbackAttempt,
    LlmRoutingDecision,
    LlmShadowDiff,
    LoopCheckpoint,
    LoopControlDecision,
    LoopStuck,
    McpAuthRequired,
    McpCatalogChanged,
    McpNotification,
    MissingToolCallVerdict,
    ModelJob,
    OrchestrationDecision,
    PackThinkingStripped,
    ProgressReported,
    ProviderUsage,
    PurposeLabel,
    RepairOutputContractApplied,
    RequireSuccessfulToolsViolation,
    ReservedTerminalVerify,
    SelfConsistencyTie,
    SemanticCacheHit,
    SemanticCacheMiss,
    SessionClosed,
    SessionHealth,
    StepJudgeDecision,
    SubagentJoin,
    SubagentStop,
    ToolBatchDisposition,
    ToolBatchProposalResolution,
    ToolCallAudit,
    ToolFormatOverride,
    TurnPhaseChanged,
    TypedCheckpoint,
    Other(String),
}

impl HarnAgentEventKind {
    pub fn as_str(&self) -> &str {
        match self {
            Self::AgentLoopStallWarning => "agent_loop_stall_warning",
            Self::AnchorChanged => "anchor_changed",
            Self::BoundaryFailure => "boundary_failure",
            Self::BudgetCircuitBreaker => "budget_circuit_breaker",
            Self::BudgetExhausted => "budget_exhausted",
            Self::CacheHit => "cache_hit",
            Self::CacheMiss => "cache_miss",
            Self::CapabilityGap => "capability_gap",
            Self::CodeLibrarianQueryNlFallback => "code_librarian_query_nl_fallback",
            Self::CompositionChildCall => "composition_child_call",
            Self::CompositionChildResult => "composition_child_result",
            Self::CompositionError => "composition_error",
            Self::CompositionFinish => "composition_finish",
            Self::CompositionStart => "composition_start",
            Self::ControlOutcome => "control_outcome",
            Self::DaemonWatchdogTripped => "daemon_watchdog_tripped",
            Self::FeedbackInjected => "feedback_injected",
            Self::FinalWrapup => "final_wrapup",
            Self::HostAttachment => "host_attachment",
            Self::HostToolResult => "host_tool_result",
            Self::IterationEnd => "iteration_end",
            Self::IterationStart => "iteration_start",
            Self::JudgeDecision => "judge_decision",
            Self::JudgeStarted => "judge_started",
            Self::LlmCallLog => "llm_call_log",
            Self::LlmFallbackAttempt => "llm_fallback_attempt",
            Self::LlmRoutingDecision => "llm_routing_decision",
            Self::LlmShadowDiff => "llm_shadow_diff",
            Self::LoopCheckpoint => "loop_checkpoint",
            Self::LoopControlDecision => "loop_control_decision",
            Self::LoopStuck => "loop_stuck",
            Self::McpAuthRequired => "mcp_auth_required",
            Self::McpCatalogChanged => "mcp_catalog_changed",
            Self::McpNotification => "mcp_notification",
            Self::MissingToolCallVerdict => "missing_tool_call_verdict",
            Self::ModelJob => "model_job",
            Self::OrchestrationDecision => "orchestration_decision",
            Self::PackThinkingStripped => "pack_thinking_stripped",
            Self::ProgressReported => "progress_reported",
            Self::ProviderUsage => "provider_usage",
            Self::PurposeLabel => "purpose_label",
            Self::RepairOutputContractApplied => "repair_output_contract_applied",
            Self::RequireSuccessfulToolsViolation => "require_successful_tools_violation",
            Self::ReservedTerminalVerify => "reserved_terminal_verify",
            Self::SelfConsistencyTie => "self_consistency_tie",
            Self::SemanticCacheHit => "semantic_cache_hit",
            Self::SemanticCacheMiss => "semantic_cache_miss",
            Self::SessionClosed => "session_closed",
            Self::SessionHealth => "session_health",
            Self::StepJudgeDecision => "step_judge_decision",
            Self::SubagentJoin => "subagent_join",
            Self::SubagentStop => "subagent_stop",
            Self::ToolBatchDisposition => "tool_batch_disposition",
            Self::ToolBatchProposalResolution => "tool_batch_proposal_resolution",
            Self::ToolCallAudit => "tool_call_audit",
            Self::ToolFormatOverride => "tool_format_override",
            Self::TurnPhaseChanged => "turn_phase_changed",
            Self::TypedCheckpoint => "typed_checkpoint",
            Self::Other(value) => value,
        }
    }
}

impl Serialize for HarnAgentEventKind {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for HarnAgentEventKind {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        Ok(match value.as_str() {
            "agent_loop_stall_warning" => Self::AgentLoopStallWarning,
            "anchor_changed" => Self::AnchorChanged,
            "boundary_failure" => Self::BoundaryFailure,
            "budget_circuit_breaker" => Self::BudgetCircuitBreaker,
            "budget_exhausted" => Self::BudgetExhausted,
            "cache_hit" => Self::CacheHit,
            "cache_miss" => Self::CacheMiss,
            "capability_gap" => Self::CapabilityGap,
            "code_librarian_query_nl_fallback" => Self::CodeLibrarianQueryNlFallback,
            "composition_child_call" => Self::CompositionChildCall,
            "composition_child_result" => Self::CompositionChildResult,
            "composition_error" => Self::CompositionError,
            "composition_finish" => Self::CompositionFinish,
            "composition_start" => Self::CompositionStart,
            "control_outcome" => Self::ControlOutcome,
            "daemon_watchdog_tripped" => Self::DaemonWatchdogTripped,
            "feedback_injected" => Self::FeedbackInjected,
            "final_wrapup" => Self::FinalWrapup,
            "host_attachment" => Self::HostAttachment,
            "host_tool_result" => Self::HostToolResult,
            "iteration_end" => Self::IterationEnd,
            "iteration_start" => Self::IterationStart,
            "judge_decision" => Self::JudgeDecision,
            "judge_started" => Self::JudgeStarted,
            "llm_call_log" => Self::LlmCallLog,
            "llm_fallback_attempt" => Self::LlmFallbackAttempt,
            "llm_routing_decision" => Self::LlmRoutingDecision,
            "llm_shadow_diff" => Self::LlmShadowDiff,
            "loop_checkpoint" => Self::LoopCheckpoint,
            "loop_control_decision" => Self::LoopControlDecision,
            "loop_stuck" => Self::LoopStuck,
            "mcp_auth_required" => Self::McpAuthRequired,
            "mcp_catalog_changed" => Self::McpCatalogChanged,
            "mcp_notification" => Self::McpNotification,
            "missing_tool_call_verdict" => Self::MissingToolCallVerdict,
            "model_job" => Self::ModelJob,
            "orchestration_decision" => Self::OrchestrationDecision,
            "pack_thinking_stripped" => Self::PackThinkingStripped,
            "progress_reported" => Self::ProgressReported,
            "provider_usage" => Self::ProviderUsage,
            "purpose_label" => Self::PurposeLabel,
            "repair_output_contract_applied" => Self::RepairOutputContractApplied,
            "require_successful_tools_violation" => Self::RequireSuccessfulToolsViolation,
            "reserved_terminal_verify" => Self::ReservedTerminalVerify,
            "self_consistency_tie" => Self::SelfConsistencyTie,
            "semantic_cache_hit" => Self::SemanticCacheHit,
            "semantic_cache_miss" => Self::SemanticCacheMiss,
            "session_closed" => Self::SessionClosed,
            "session_health" => Self::SessionHealth,
            "step_judge_decision" => Self::StepJudgeDecision,
            "subagent_join" => Self::SubagentJoin,
            "subagent_stop" => Self::SubagentStop,
            "tool_batch_disposition" => Self::ToolBatchDisposition,
            "tool_batch_proposal_resolution" => Self::ToolBatchProposalResolution,
            "tool_call_audit" => Self::ToolCallAudit,
            "tool_format_override" => Self::ToolFormatOverride,
            "turn_phase_changed" => Self::TurnPhaseChanged,
            "typed_checkpoint" => Self::TypedCheckpoint,
            _ => Self::Other(value),
        })
    }
}

/// Params carried by a `_harn/agentEvent` notification.
///
/// `sessionId` and `kind` are stable. Kind-specific fields stay flattened so
/// the generated binding round-trips every current and future event payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnAgentEventParams {
    pub session_id: String,
    pub kind: HarnAgentEventKind,
    #[serde(default, flatten)]
    pub fields: Map<String, Value>,
}

/// JSON-RPC envelope for `_harn/agentEvent`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnAgentEventNotification {
    pub jsonrpc: String,
    pub method: String,
    pub params: HarnAgentEventParams,
    #[serde(default, flatten)]
    pub fields: Map<String, Value>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineCursor {
    #[serde(default)]
    pub topics: std::collections::BTreeMap<String, u64>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineQuery {
    #[serde(default)]
    #[serde(rename = "sessionId")]
    pub session_id: Option<String>,
    #[serde(default)]
    #[serde(rename = "runId")]
    pub run_id: Option<String>,
    #[serde(default)]
    #[serde(rename = "runPath")]
    pub run_path: Option<String>,
    #[serde(default)]
    #[serde(rename = "projectId")]
    pub project_id: Option<String>,
    #[serde(default)]
    #[serde(rename = "fromCursor")]
    pub from_cursor: HarnSessionTimelineCursor,
    #[serde(default)]
    pub limit: Option<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineReference {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "eventId")]
    pub event_id: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub topic: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineLink {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "eventId")]
    pub event_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "spanId")]
    pub span_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "targetId")]
    pub target_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "traceId")]
    pub trace_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineNode {
    pub id: String,
    #[serde(default)]
    pub children: Vec<String>,
    pub category: String,
    pub kind: String,
    pub name: String,
    pub status: String,
    #[serde(default)]
    pub attributes: Value,
    #[serde(default)]
    pub references: Vec<HarnSessionTimelineReference>,
    #[serde(default)]
    pub links: Vec<HarnSessionTimelineLink>,
    pub order: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "durationMs")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "occurredAtMs")]
    pub occurred_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "parentId")]
    pub parent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "spanId")]
    pub span_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "startMs")]
    pub start_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "traceId")]
    pub trace_id: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineCoverage {
    #[serde(default)]
    pub returned: usize,
    #[serde(default)]
    pub available: Option<usize>,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineSnapshot {
    #[serde(rename = "schemaVersion")]
    pub schema_version: u32,
    pub query: HarnSessionTimelineQuery,
    pub cursor: HarnSessionTimelineCursor,
    #[serde(default)]
    pub coverage: HarnSessionTimelineCoverage,
    pub nodes: Vec<HarnSessionTimelineNode>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnSessionTimelineUpdate {
    #[serde(rename = "schemaVersion")]
    pub schema_version: u32,
    pub cursor: HarnSessionTimelineCursor,
    pub node: HarnSessionTimelineNode,
}
