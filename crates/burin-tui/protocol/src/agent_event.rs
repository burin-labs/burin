//! The `_harn/agentEvent` vocabulary and its decoder.
//!
//! Harn owns the wire vocabulary; this module is the projection of it that
//! the TUI matches on. Kept apart from the ACP request/response types in
//! `lib.rs` because it grows with Harn's event list rather than with the
//! protocol itself.

use serde::Deserialize;
use serde_json::Value;

use crate::harn_protocol_generated::{HarnAgentEventKind, HarnProviderUsage};
use crate::permission::decode_permission_activity;
use crate::{
    BudgetExhaustedInfo, ContextTokenBreakdown, GuidanceResolution, HarnLlmErrorCategory,
    HarnLlmErrorReason, HarnToolPermissionActivityRecord, ReviewChangeset, SessionGoalObservation,
    CONTEXT_ASSEMBLY_RECEIPT_SCHEMA, CONTEXT_TOKEN_BREAKDOWN_SCHEMA,
    SESSION_GOAL_OBSERVATION_SCHEMA,
};

/// Schema of the checkpoint a Burin pipeline emits while a project check it
/// started itself (not a tool call the agent made) is running.
pub const HOST_CHECK_PROGRESS_SCHEMA: &str = "burin.host_check_progress.v1";

/// One sample of a project check Burin runs on its own: `started`, `running`
/// (sent every interval while the process lives), `finished`, or `timed_out`
/// when Burin stopped it at its wall bound.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct HostCheckProgress {
    pub command: String,
    pub phase: String,
    pub elapsed_ms: u64,
    pub limit_ms: u64,
    pub new_output_bytes: u64,
}

/// Harn's complete provider ledger for the run so far, including calls made
/// before the loop opened. `unpriced_calls` distinguishes a partial priced
/// subtotal from a complete total; `known_cost_usd` carries the priced floor.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RunUsageInfo {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cost_usd: Option<f64>,
    pub known_cost_usd: f64,
    /// Provider calls for which the ledger has no price.
    pub unpriced_calls: u64,
    /// Provider calls with unreported usage; absent on older iteration ledgers.
    pub usage_unknown_calls: Option<u64>,
    /// Every physical provider call so far, including those before the loop.
    pub provider_call_count: u64,
}

impl RunUsageInfo {
    fn decode(value: &Value) -> Option<Self> {
        value.as_object()?;
        Some(Self {
            input_tokens: u64_field(value, "input_tokens"),
            output_tokens: u64_field(value, "output_tokens"),
            cache_read_tokens: u64_field(value, "cache_read_tokens"),
            cache_write_tokens: u64_field(value, "cache_write_tokens"),
            cost_usd: value.get("cost_usd").and_then(Value::as_f64),
            known_cost_usd: f64_field(value, "known_cost_usd"),
            unpriced_calls: u64_field(value, "unpriced_calls"),
            usage_unknown_calls: value.get("usage_unknown_calls").and_then(Value::as_u64),
            provider_call_count: u64_field(value, "provider_call_count"),
        })
    }

    fn decode_provider_usage(value: &Value) -> Option<(Self, String, String, bool)> {
        let usage: HarnProviderUsage = serde_json::from_value(value.clone()).ok()?;
        let provider_call_count = u64::try_from(usage.provider_call_count).ok()?;
        if provider_call_count == 0 {
            return None;
        }
        let run_usage = Self {
            input_tokens: u64::try_from(usage.input_tokens).ok()?,
            output_tokens: u64::try_from(usage.output_tokens).ok()?,
            cache_read_tokens: u64::try_from(usage.cache_read_tokens).ok()?,
            cache_write_tokens: u64::try_from(usage.cache_write_tokens).ok()?,
            cost_usd: usage.cost_usd.and_then(|cost| cost.as_f64()),
            known_cost_usd: usage.known_cost_usd.as_f64()?,
            unpriced_calls: u64::try_from(usage.unpriced_calls).ok()?,
            usage_unknown_calls: Some(u64::try_from(usage.usage_unknown_calls).ok()?),
            provider_call_count,
        };
        Some((
            run_usage,
            usage.run_id,
            usage.parent_session_id,
            usage.lineage_known,
        ))
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum AgentEventInfo {
    /// A settled provider attempt and Harn's cumulative physical usage.
    ProviderUsage {
        run_usage: RunUsageInfo,
        run_id: String,
        parent_session_id: String,
        lineage_known: bool,
    },
    /// `iteration_start`: the agent loop opened a new iteration (one provider
    /// call attempt is about to begin). `iteration` is the zero-based loop index
    /// when Harn supplies one. Distinct from [`AgentEventInfo::IterationEnd`]:
    /// an iteration that wedges AFTER the pre-flight classification call emits a
    /// start but no end, so this is the attempt witness `IterationEnd` cannot be
    /// (it would report zero completed calls and mask the wedge as a no-op).
    IterationStart { iteration: Option<u64> },
    /// `iteration_end`: the run's provider ledger after one iteration. Harn
    /// owns the totals; a host adopts them and never sums iterations itself.
    IterationEnd {
        run_usage: Option<RunUsageInfo>,
        /// The provider call's typed failure, when the iteration ended on one.
        provider_error: Option<IterationProviderError>,
    },
    /// `budget_exhausted`: a hard ceiling fired. The typed record preserves the
    /// limit and safe pre-call projection when Harn supplies them.
    BudgetExhausted(BudgetExhaustedInfo),
    /// `purpose_label`: a plain-language heading Harn published for the run of
    /// tool calls that follows. Presentation metadata — it carries no control
    /// meaning, and a turn without one is the normal case.
    PurposeLabel {
        label: String,
        /// `declared` when the agent wrote it, `inferred` when a harness-side
        /// labeler summarized calls that already ran.
        source: String,
    },
    /// `typed_checkpoint` carrying `schema: burin.escalation_receipt.v1`.
    /// The full receipt remains available for meter/UI ingestion.
    EscalationReceipt { receipt: Value },
    /// `typed_checkpoint` carrying `schema: burin.skill_state.v1`.
    /// The full checkpoint remains available for UI/persistence ingestion.
    SkillState { checkpoint: Value },
    /// `typed_checkpoint` carrying an objective digest, never goal text.
    SessionGoalObservation { observation: SessionGoalObservation },
    /// `typed_checkpoint` carrying `schema: harn.llm.context_token_breakdown.v1`.
    /// Harn owns the accounting; clients render the latest request breakdown.
    ContextTokenBreakdown { breakdown: ContextTokenBreakdown },
    /// The ordered, delivered and omitted guidance files in the actual prompt.
    GuidanceResolution { resolution: GuidanceResolution },
    /// Burin's live projection of Harn's typed `usage.provider_attempts` for
    /// one logical LLM call. Harn owns retry classification; clients only
    /// aggregate these already-classified counters.
    ProviderAttempts { attempts: ProviderAttemptsInfo },
    /// One invocation recorded by Harn `std/llm/handlers.with_logging`.
    /// This proves the configured provider caller was invoked, including when
    /// the call returned an error; it does not claim a successful response or
    /// the identity of the service that ultimately served the request.
    LlmCallLog { call: LlmCallLogInfo },
    /// Harn-owned symbol-level summary rendered before ordinary review hunks.
    ReviewChangeset { summary: ReviewChangeset },
    /// Harn-owned `harn.agent_terminal.v1` typed checkpoint.
    AgentTerminal {
        terminal: Value,
        goal_outcome: Option<Value>,
    },
    /// `typed_checkpoint` carrying [`HOST_CHECK_PROGRESS_SCHEMA`].
    HostCheckProgress { progress: HostCheckProgress },
    /// Harn-owned, value-free permission decision activity. The typed DTO is
    /// generated from Harn's portable activity vocabulary.
    ToolPermissionActivity {
        activity: HarnToolPermissionActivityRecord,
    },
    /// `mcp_catalog_changed`: the effective MCP catalog should be fetched
    /// again through Harn's `mcp/catalog` request.
    McpCatalogChanged {
        server: Option<String>,
        reason: String,
    },
    /// `mcp_auth_required`: Harn encountered an MCP 401 and the client should
    /// ask Harn for an authorization URL. Token exchange remains in Harn.
    McpAuthRequired {
        server: String,
        resource: String,
        scope: Option<String>,
    },
    /// `feedback_injected`: Harn intervention for the transcript or pace HUD.
    /// `stop_reason` is set when the injection also stops the loop.
    FeedbackInjected {
        kind: Option<String>,
        stop_reason: Option<String>,
        content: Option<String>,
        delivered: Option<bool>,
    },
    /// Harn `loop_stuck`; `action`/`terminal` distinguish warning from handoff.
    LoopStuck {
        message: Option<String>,
        pattern: Option<String>,
        action: Option<String>,
        terminal: bool,
    },
    /// Harn's end-of-turn review: the bound verifier
    /// (`reserved_terminal_verify`) or the completion judge
    /// (`judge_started` / `judge_decision`).
    ///
    /// This window costs real wall clock — a third of the task on the trial in
    /// bc#6934 — while producing no tool row and no streamed text, so without a
    /// typed projection it reads to the user as a hang. The decode carries
    /// facts only; the words belong to the render layer.
    ReviewActivity {
        stage: ReviewStage,
        phase: ReviewPhase,
        /// Harn's own reason/next-step line, when it supplied one.
        detail: Option<String>,
    },
    /// `tool_format_override`: the resolved tool-calling style for this route
    /// is not the one the catalog recommends.
    ///
    /// Harn emits this as a typed event AND writes a composed warning line to
    /// its own stderr. The line is built for a command-line reader and names
    /// wire concerns; a terminal surface owns its own screen, so it takes the
    /// facts from here and says them in its own words instead (bc#8980).
    ///
    /// `steered` distinguishes the two cases that need different sentences:
    /// Harn overrode the request to match the route, or Harn honoured a
    /// request the route does not recommend.
    ToolFormatOverride {
        model: Option<String>,
        steered: bool,
    },
    /// Any other agent-event kind — carried so the caller can ignore it.
    Other { kind: String },
}

/// Which half of the end-of-turn review emitted a [`AgentEventInfo::ReviewActivity`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReviewStage {
    /// The reserved terminal verifier — harn runs the project's own checks.
    Verifier,
    /// The completion judge — a model call reviewing the finished turn.
    Judge,
}

/// Where a review episode is in its lifecycle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReviewPhase {
    /// The review has started and is holding the turn open. This is the only
    /// phase that arrives while the user is actually waiting.
    Started,
    /// The review accepted the work.
    Passed,
    /// The review rejected the work and the turn is ending unverified.
    Failed,
    /// The review rejected the work and granted the agent another attempt.
    Retrying,
    /// The review reached no verdict: it timed out, could not start, had
    /// nothing to check, or was switched off. Never a pass.
    NotRun,
}

pub const PROVIDER_ATTEMPTS_CHECKPOINT_SCHEMA: &str = "burin.llm_provider_attempts.v1";

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
pub struct ProviderAttemptsInfo {
    pub total: u64,
    #[serde(default)]
    pub rate_limited: u64,
    #[serde(default)]
    pub empty_completion: u64,
    #[serde(default)]
    pub other: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LlmCallLogInfo {
    pub requested_provider: Option<String>,
    pub requested_model: Option<String>,
    pub status: Option<String>,
    pub iteration: Option<u64>,
    pub attempt: Option<u64>,
}

/// Decode a `_harn/agentEvent` notification's `params` into the spend-relevant
/// projection (`burin#1480`). Returns `None` when `params` carries no `kind`
/// (not a well-formed agent event). Unknown kinds map to
/// A provider call's typed failure, from `iterationInfo.provider_error`.
///
/// `category` and `reason` are Harn's generated vocabularies. `code` and
/// `rule` are deliberately not carried: no host may branch on them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IterationProviderError {
    pub category: HarnLlmErrorCategory,
    pub reason: Option<HarnLlmErrorReason>,
    pub provider: Option<String>,
    pub model: Option<String>,
}

impl IterationProviderError {
    fn decode(value: &Value) -> Option<Self> {
        let category = value.get("category").and_then(Value::as_str)?;
        Some(Self {
            category: HarnLlmErrorCategory::from_wire(category),
            reason: value
                .get("reason")
                .and_then(Value::as_str)
                .map(HarnLlmErrorReason::from_wire),
            provider: non_empty_string(value, "provider"),
            model: non_empty_string(value, "model"),
        })
    }

    /// The person's inference boundary refused this route before any request
    /// left the machine. Harn raises exactly this pair for that refusal and
    /// for nothing else on a model call.
    #[must_use]
    pub fn is_inference_boundary_refusal(&self) -> bool {
        self.category == HarnLlmErrorCategory::EgressBlocked
            && self.reason == Some(HarnLlmErrorReason::PolicyDenied)
    }

    /// The provider answered and refused the key. A missing key never gets this
    /// far, so the two keep different remedies.
    #[must_use]
    pub fn is_key_rejection(&self) -> bool {
        self.reason == Some(HarnLlmErrorReason::AuthFailure)
    }

    /// `provider/model`, or whichever half Harn reported.
    #[must_use]
    pub fn route(&self) -> Option<String> {
        match (self.provider.as_deref(), self.model.as_deref()) {
            (Some(provider), Some(model)) => Some(format!("{provider}/{model}")),
            (Some(one), None) | (None, Some(one)) => Some(one.to_string()),
            (None, None) => None,
        }
    }
}

/// [`AgentEventInfo::Other`] so callers exhaustively match without dropping.
pub fn decode_agent_event(params: &Value) -> Option<AgentEventInfo> {
    let kind = params.get("kind").and_then(Value::as_str)?;
    match kind {
        kind if kind == HarnAgentEventKind::ProviderUsage.as_str() => {
            let (run_usage, run_id, parent_session_id, lineage_known) = params
                .get("run_usage")
                .and_then(RunUsageInfo::decode_provider_usage)?;
            Some(AgentEventInfo::ProviderUsage {
                run_usage,
                run_id,
                parent_session_id,
                lineage_known,
            })
        }
        "iteration_start" => Some(AgentEventInfo::IterationStart {
            iteration: params.get("iteration").and_then(Value::as_u64),
        }),
        "iteration_end" => {
            let info = params.get("iterationInfo").unwrap_or(&Value::Null);
            Some(AgentEventInfo::IterationEnd {
                run_usage: info.get("run_usage").and_then(RunUsageInfo::decode),
                provider_error: info
                    .get("provider_error")
                    .and_then(IterationProviderError::decode),
            })
        }
        "llm_call_log" => Some(AgentEventInfo::LlmCallLog {
            call: LlmCallLogInfo {
                requested_provider: non_empty_string(params, "provider"),
                requested_model: non_empty_string(params, "model"),
                status: non_empty_string(params, "status"),
                iteration: params.get("iteration").and_then(Value::as_u64),
                attempt: params.get("attempt").and_then(Value::as_u64),
            },
        }),
        "purpose_label" => {
            let label = params.get("label").and_then(Value::as_str)?.trim();
            if label.is_empty() {
                return None;
            }
            Some(AgentEventInfo::PurposeLabel {
                label: label.to_string(),
                source: params
                    .get("source")
                    .and_then(Value::as_str)
                    .unwrap_or("declared")
                    .to_string(),
            })
        }
        "tool_format_override" => {
            // Harn's own renderer reads `metadata` when present and the event
            // body otherwise, so accept the same two shapes rather than
            // assuming one and reading nothing on the other.
            let body = params.get("metadata").unwrap_or(params);
            Some(AgentEventInfo::ToolFormatOverride {
                model: body
                    .get("model")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|model| !model.is_empty())
                    .map(str::to_string),
                steered: body
                    .get("steered")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
            })
        }
        "budget_exhausted" => Some(AgentEventInfo::BudgetExhausted(BudgetExhaustedInfo {
            kind: field_alias(params, &["budgetKind", "budget_kind"])
                .and_then(Value::as_str)
                .map(str::to_string),
            max_iterations: field_alias(params, &["maxIterations", "max_iterations"])
                .and_then(Value::as_u64),
            wall_clock_ms: field_alias(params, &["wallClockMs", "wall_clock_ms"])
                .and_then(Value::as_u64),
            cost_usd: field_alias(params, &["costUsd", "cost_usd"]).and_then(Value::as_f64),
            limit: params
                .get("limit")
                .and_then(Value::as_str)
                .map(str::to_string),
            limit_value: field_alias(params, &["limitValue", "limit_value"])
                .and_then(Value::as_number)
                .cloned(),
            projected_cost_usd: field_alias(params, &["projectedCostUsd", "projected_cost_usd"])
                .and_then(Value::as_f64),
            session_cost_usd: field_alias(params, &["sessionCostUsd", "session_cost_usd"])
                .and_then(Value::as_f64),
            projected_input_tokens: field_alias(
                params,
                &["projectedInputTokens", "projected_input_tokens"],
            )
            .and_then(Value::as_u64),
            projected_output_tokens: field_alias(
                params,
                &["projectedOutputTokens", "projected_output_tokens"],
            )
            .and_then(Value::as_u64),
            provider: params
                .get("provider")
                .and_then(Value::as_str)
                .map(str::to_string),
            model: params
                .get("model")
                .and_then(Value::as_str)
                .map(str::to_string),
        })),
        "typed_checkpoint" => {
            let receipt = params
                .get("checkpoint")
                .or_else(|| params.get("typedCheckpoint"))
                .unwrap_or(params);
            match receipt.get("schema").and_then(Value::as_str) {
                Some("burin.escalation_receipt.v1") => Some(AgentEventInfo::EscalationReceipt {
                    receipt: receipt.clone(),
                }),
                Some("burin.skill_state.v1") => Some(AgentEventInfo::SkillState {
                    checkpoint: receipt.clone(),
                }),
                Some(SESSION_GOAL_OBSERVATION_SCHEMA) => serde_json::from_value(receipt.clone())
                    .ok()
                    .map(|observation| AgentEventInfo::SessionGoalObservation { observation })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some(PROVIDER_ATTEMPTS_CHECKPOINT_SCHEMA) => receipt
                    .get("provider_attempts")
                    .cloned()
                    .and_then(|attempts| serde_json::from_value(attempts).ok())
                    .map(|attempts| AgentEventInfo::ProviderAttempts { attempts })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some(CONTEXT_TOKEN_BREAKDOWN_SCHEMA) => serde_json::from_value(receipt.clone())
                    .ok()
                    .map(|breakdown| AgentEventInfo::ContextTokenBreakdown { breakdown })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some(CONTEXT_ASSEMBLY_RECEIPT_SCHEMA) => serde_json::from_value(receipt.clone())
                    .ok()
                    .and_then(|resolution: GuidanceResolution| {
                        (resolution.guidance_files_found == resolution.guidance_files.len())
                            .then_some(AgentEventInfo::GuidanceResolution { resolution })
                    })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some("harn.review_changeset.v1") => serde_json::from_value(receipt.clone())
                    .ok()
                    .map(|summary| AgentEventInfo::ReviewChangeset { summary })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some(HOST_CHECK_PROGRESS_SCHEMA) => serde_json::from_value(receipt.clone())
                    .ok()
                    .map(|progress| AgentEventInfo::HostCheckProgress { progress })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                Some("harn.agent_terminal.v1") => Some(AgentEventInfo::AgentTerminal {
                    terminal: receipt.get("terminal").cloned().unwrap_or(Value::Null),
                    goal_outcome: receipt.get("goal_outcome").cloned(),
                }),
                Some("harn.tool_permission_activity.v1") => decode_permission_activity(receipt)
                    .map(|activity| AgentEventInfo::ToolPermissionActivity { activity })
                    .or_else(|| {
                        Some(AgentEventInfo::Other {
                            kind: "typed_checkpoint".to_string(),
                        })
                    }),
                _ => Some(AgentEventInfo::Other {
                    kind: "typed_checkpoint".to_string(),
                }),
            }
        }
        "mcp_catalog_changed" => Some(AgentEventInfo::McpCatalogChanged {
            server: params
                .get("server")
                .and_then(Value::as_str)
                .filter(|server| !server.is_empty())
                .map(str::to_string),
            reason: params
                .get("reason")
                .and_then(Value::as_str)
                .unwrap_or("catalog_changed")
                .to_string(),
        }),
        "mcp_auth_required" => Some(AgentEventInfo::McpAuthRequired {
            server: params
                .get("server")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            resource: params
                .get("resource")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            scope: params
                .get("scope")
                .and_then(Value::as_str)
                .filter(|scope| !scope.is_empty())
                .map(str::to_string),
        }),
        "feedback_injected" => Some(AgentEventInfo::FeedbackInjected {
            content: params
                .get("content")
                .and_then(Value::as_str)
                .map(str::to_string),
            delivered: params.get("delivered").and_then(Value::as_bool),
            // The feedback kind. The pinned engine emits `feedbackKind` from
            // `harn-serve/src/adapters/acp/events/orchestration_events.rs`,
            // which is the ONLY spelling it sends — it must stay first. The
            // remaining spellings are legacy tolerance for an older engine and
            // are not emitted by any current code path.
            kind: params
                .get("feedbackKind")
                .or_else(|| params.get("feedback_kind"))
                .or_else(|| params.get("injection_kind"))
                .or_else(|| params.get("injectionKind"))
                .or_else(|| params.get("kind_detail"))
                .and_then(Value::as_str)
                .filter(|kind| !kind.is_empty())
                .map(str::to_string),
            stop_reason: params
                .get("stop_reason")
                .or_else(|| params.get("stopReason"))
                .and_then(Value::as_str)
                .filter(|reason| !reason.is_empty())
                .map(str::to_string),
        }),
        "loop_stuck" => Some(AgentEventInfo::LoopStuck {
            message: params
                .get("message")
                .and_then(Value::as_str)
                .filter(|message| !message.is_empty())
                .map(str::to_string),
            // The detected pattern label, when harn supplies one. Tolerate the
            // common spellings so the notice is robust to the wire field name.
            pattern: params
                .get("pattern")
                .or_else(|| params.get("pattern_id"))
                .or_else(|| params.get("patternId"))
                .and_then(Value::as_str)
                .filter(|pattern| !pattern.is_empty())
                .map(str::to_string),
            action: params
                .get("action")
                .and_then(Value::as_str)
                .filter(|action| !action.is_empty())
                .map(str::to_string),
            terminal: params
                .get("terminal")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        }),
        // The verifier's own lifecycle, all four phases on one kind. `phase` is
        // the discriminator rather than a payload `kind` field because the
        // emitter overwrites `kind` with the event name on the way out, so a
        // payload `kind` never survives to the client.
        "reserved_terminal_verify" => {
            let phase = params.get("phase").and_then(Value::as_str)?;
            let phase = match phase {
                "verify_started" => ReviewPhase::Started,
                "verify_passed" => ReviewPhase::Passed,
                "verify_failed" => ReviewPhase::Failed,
                "grant" => ReviewPhase::Retrying,
                // An unknown phase is a harn contract this client predates.
                // Dropping it is correct: inventing a phase would put a wrong
                // progress claim on screen, which is the defect this decode
                // exists to fix.
                _ => return None,
            };
            Some(AgentEventInfo::ReviewActivity {
                stage: ReviewStage::Verifier,
                phase,
                detail: params
                    .get("terminal_status")
                    .or_else(|| params.get("terminalStatus"))
                    .and_then(Value::as_str)
                    .filter(|status| !status.is_empty())
                    .map(str::to_string),
            })
        }
        "judge_started" => Some(AgentEventInfo::ReviewActivity {
            stage: ReviewStage::Judge,
            phase: ReviewPhase::Started,
            detail: None,
        }),
        "judge_decision" => {
            // The same event carries the deterministic completion checks, which
            // are instantaneous and cost the user no wall clock. This surface
            // exists to explain waiting, so a $0 structural verdict is noise
            // here — it belongs in diagnostics, not on the status line.
            if params.get("source").and_then(Value::as_str) == Some("deterministic") {
                return None;
            }
            let verdict = params.get("verdict").and_then(Value::as_str).unwrap_or("");
            Some(AgentEventInfo::ReviewActivity {
                stage: ReviewStage::Judge,
                // A judge that says `continue` has vetoed the finish and sent
                // the agent back for another turn; that is the case a user is
                // most likely to read as the agent looping, so it must not
                // decode as a plain pass.
                phase: if verdict == "continue" {
                    ReviewPhase::Retrying
                } else {
                    ReviewPhase::Passed
                },
                detail: params
                    .get("nextStep")
                    .or_else(|| params.get("next_step"))
                    .or_else(|| params.get("reason"))
                    .and_then(Value::as_str)
                    .filter(|detail| !detail.is_empty())
                    .map(str::to_string),
            })
        }
        other => Some(AgentEventInfo::Other {
            kind: other.to_string(),
        }),
    }
}

fn f64_field(value: &Value, key: &str) -> f64 {
    value.get(key).and_then(Value::as_f64).unwrap_or(0.0)
}

fn field_alias<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    keys.iter().find_map(|key| value.get(*key))
}

fn u64_field(value: &Value, key: &str) -> u64 {
    value.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn non_empty_string(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|value| value.chars().take(256).collect())
}
