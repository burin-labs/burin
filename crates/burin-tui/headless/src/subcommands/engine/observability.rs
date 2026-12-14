//! What a finished turn leaves behind: the usage ledger, the conversation
//! snapshot/NDJSON pair, and the structured envelope fields a failed turn
//! carries. [`settle_prompt_turn`] is the seam every engine subcommand routes
//! its turn result through, so recording a success and reporting a failure stay
//! one decision instead of two call sites that can drift.

use std::path::Path;

use anyhow::{Context, Result};
use burin_tui_session_core::{classify_prompt_error, outcome_kind_for_stop};
use burin_tui_util::{
    conversation_store::{
        persist_headless_conversation, ConversationMetadata, ConversationPipelineLog,
        ConversationToolEvent, ConversationTurnFacts,
    },
    secret_redaction::{redact_secrets_in_text, redact_secrets_in_value},
    usage_store::{
        append_project_record, current_epoch_ms, headless_usage_store_enabled, UsageRecord,
        UsageTotals,
    },
};
use serde_json::Value;

use crate::command_error::CommandError;
use crate::engine_driver::{agent_turn_to_value, AgentTurn, PromptResponseError};
use crate::exit;
use crate::model_resolve::ResolvedModel;

/// Record a settled turn and map a prompt failure into a structured command
/// error. Both arms are observability decisions, so they share one seam rather
/// than being re-wired per subcommand.
pub(super) fn settle_prompt_turn(
    project_root: &str,
    task: &str,
    resolved: &ResolvedModel,
    reasoning_effort: Option<&super::reasoning_effort::ReasoningEffortRequest>,
    result: Result<AgentTurn>,
) -> Result<AgentTurn> {
    let record_usage = |turn: &AgentTurn| {
        append_headless_usage_if_enabled(project_root, turn, resolved);
    };
    let map_failure = |error| {
        prompt_error_to_command_error(project_root, task, resolved, reasoning_effort, error)
    };
    result.inspect(record_usage).map_err(map_failure)
}

pub(super) fn append_headless_usage_if_enabled(
    project_root: &str,
    turn: &AgentTurn,
    resolved: &ResolvedModel,
) {
    if !headless_usage_store_enabled() {
        return;
    }
    for record in headless_usage_records(current_epoch_ms(), turn, resolved) {
        let _ = append_project_record(project_root, &record);
    }
}

fn headless_usage_records(
    recorded_at_ms: i64,
    turn: &AgentTurn,
    resolved: &ResolvedModel,
) -> Vec<UsageRecord> {
    let mut records = Vec::new();
    let mut previous = UsageTotals::default();
    for checkpoint in &turn.usage_checkpoints {
        if let Some(record) = headless_usage_record(
            recorded_at_ms,
            turn,
            resolved,
            UsageRoute {
                provider: checkpoint.provider.as_deref(),
                model: checkpoint.model.as_deref(),
                serving_base_url: checkpoint.serving_base_url.as_deref(),
                inference_boundary_rule: checkpoint.inference_boundary_rule.as_deref(),
                cache_supported: checkpoint.cache_supported,
            },
            checkpoint.totals.delta_since(previous),
        ) {
            records.push(record);
        }
        previous = checkpoint.totals;
    }
    if let Some(record) = headless_usage_record(
        recorded_at_ms,
        turn,
        resolved,
        UsageRoute::default(),
        turn.usage_totals.delta_since(previous),
    ) {
        records.push(record);
    }
    records
}

#[derive(Clone, Copy, Debug, Default)]
struct UsageRoute<'a> {
    provider: Option<&'a str>,
    model: Option<&'a str>,
    serving_base_url: Option<&'a str>,
    inference_boundary_rule: Option<&'a str>,
    cache_supported: Option<bool>,
}

fn headless_usage_record(
    recorded_at_ms: i64,
    turn: &AgentTurn,
    resolved: &ResolvedModel,
    route: UsageRoute<'_>,
    delta: burin_tui_util::usage_store::UsageDelta,
) -> Option<UsageRecord> {
    UsageRecord::new(
        recorded_at_ms,
        &turn.session_id,
        route.provider.unwrap_or(&resolved.provider),
        route.model.unwrap_or(&resolved.model_id),
        delta,
    )
    .map(|record| {
        record
            .with_serving_base_url(route.serving_base_url)
            .with_inference_boundary_rule(route.inference_boundary_rule)
            .with_cache_supported(route.cache_supported)
    })
}

pub(super) fn attach_observability_artifacts(
    project_root: &str,
    task: &str,
    turn: &AgentTurn,
    resolved: &ResolvedModel,
    value: &mut Value,
) -> Result<()> {
    anyhow::ensure!(value.is_object(), "agent turn result must be a JSON object");
    // A stop during preparation never opened a session and therefore has no
    // session artifacts to persist. Keep its original terminal outcome.
    if turn.session_id.is_empty() && turn.session_projection.is_none() && !turn.completed {
        return Ok(());
    }
    let projection = turn
        .session_projection
        .as_ref()
        .context("headless turn has no captured engine session store")?;
    let workspace = Path::new(project_root).canonicalize()?;
    anyhow::ensure!(
        workspace == projection.workspace(),
        "headless turn belongs to a different workspace"
    );
    let database = projection.database_path();
    // A shared selected store may contain another workspace's session with the
    // same ID. Reject it before updating metadata or appending any events.
    burin_tui_util::session_catalog::describe_project_session_at_store(
        &database,
        projection.workspace(),
        &turn.session_id,
    )?;
    let artifacts = persist_conversation_artifacts(
        &workspace.to_string_lossy(),
        &database,
        task,
        turn,
        resolved,
        value,
    )
    .context("persist canonical headless session")?;
    // The engine already wrote the full Harn session chronology. Ask Harn to
    // project its own typed run record from that source after Burin has added
    // the terminal metadata and closed the session. A record is linked only
    // after the file exists, so a failed projection cannot leave a saved
    // session claiming an incomplete artifact.
    let run_record = projection
        .project(&turn.session_id)
        .context("materialize canonical Harn run record")?
        .context("selected session has no run record")?;
    let record = burin_tui_engine::load_run_record(&run_record)
        .map_err(|error| anyhow::anyhow!(error.to_string()))
        .context("read the canonical Harn run record")?;
    anyhow::ensure!(
        record.id == turn.session_id,
        "run record belongs to another session"
    );
    if let Some(usage) = record.usage {
        let (delegated_cost, delegated_floor) = turn.delegated_usage.cost_totals();
        value["usage"]["total_known_cost_usd"] =
            serde_json::json!(usage.known_cost_usd + delegated_cost);
        value["usage"]["total_cost_usd"] = serde_json::json!(usage
            .cost_usd
            .filter(|_| !delegated_floor)
            .map(|cost| cost + delegated_cost));
        value["usage"]["total_cost_coverage"] =
            serde_json::json!(if turn.delegated_usage.is_empty() {
                "latest_run_record"
            } else {
                "latest_run_record_and_delegated_iteration_events"
            });
    }
    if let Some(physical) = &turn.physical_usage {
        let checkpoint = &physical.checkpoint;
        value["usage"]["total_known_cost_usd"] = serde_json::json!(checkpoint.totals.cost_usd);
        value["usage"]["total_cost_usd"] = serde_json::json!(
            (!checkpoint.totals.cost_is_floor).then_some(checkpoint.totals.cost_usd)
        );
        value["usage"]["total_provider_calls"] = serde_json::json!(checkpoint.provider_calls);
        value["usage"]["total_cost_coverage"] = serde_json::json!("live_provider_ledger");
    }
    if let Some(direct) = &turn.direct_physical_usage {
        let totals = direct.checkpoint.totals;
        let tokens_known = direct.usage_unknown_calls == Some(0);
        burin_tui_util::session_catalog::record_project_run_usage_at_store(
            &database,
            projection.workspace(),
            &turn.session_id,
            burin_tui_util::session_catalog::SessionRunUsage {
                input_tokens: tokens_known.then_some(totals.input_tokens),
                output_tokens: tokens_known.then_some(totals.output_tokens),
                cost_usd_micros: (!totals.cost_is_floor)
                    .then_some(totals.cost_usd)
                    .and_then(cost_usd_micros),
            },
        )
        .context("record Harn's measured session usage")?;
    }
    crate::budget_attribution::complete_from_run_record(value, &run_record, &turn.session_id);
    super::reasoning_effort::complete_from_run_record(value, &run_record)?;
    let Some(object) = value.as_object_mut() else {
        unreachable!("agent turn result shape checked before persistence")
    };
    object.insert("model".to_string(), model_observability(resolved));
    object.insert(
        "conversation_artifacts".to_string(),
        serde_json::json!({
            "session_store": artifacts.store_path.display().to_string(),
            "run_record": run_record.display().to_string(),
        }),
    );
    Ok(())
}

fn model_observability(resolved: &ResolvedModel) -> Value {
    serde_json::json!({
        "provider": &resolved.provider,
        "model_id": &resolved.model_id,
        "tool_format": &resolved.tool_format,
        "context_window": resolved.context_window,
        "runtime_context_window": resolved.runtime_context_window,
        "selected_context_window": resolved.effective_context_window(),
    })
}

pub(super) fn prompt_error_to_command_error(
    project_root: &str,
    task: &str,
    resolved: &ResolvedModel,
    reasoning_effort: Option<&super::reasoning_effort::ReasoningEffortRequest>,
    error: anyhow::Error,
) -> anyhow::Error {
    let prompt_error = match error.downcast::<PromptResponseError>() {
        Ok(prompt_error) => prompt_error,
        Err(error) => return error,
    };
    let Some(turn) = prompt_error.partial_turn.as_deref() else {
        return anyhow::Error::new(prompt_error);
    };
    append_headless_usage_if_enabled(project_root, turn, resolved);

    let rendered_error = redact_secrets_in_text(&prompt_error.to_string());
    let terminal_class = classify_prompt_error(&rendered_error, prompt_error.data.as_ref());
    let mut value = agent_turn_to_value(turn, task);
    if let Some(reasoning_effort) = reasoning_effort {
        reasoning_effort.attach_request(&mut value);
    }
    // A failed run must never report zero usage it did not measure: when the
    // turn died before any iteration opened, the accumulator's zeros are
    // absence, not measurement, so the rollup is null rather than zero.
    if turn.iteration_attempts == 0 && turn.llm_call_count == 0 {
        if let Some(object) = value.as_object_mut() {
            object.insert("usage".to_string(), Value::Null);
        }
    }
    attach_prompt_error_fields(&mut value, &prompt_error, &rendered_error, terminal_class);
    if let Err(persistence_error) =
        attach_observability_artifacts(project_root, task, turn, resolved, &mut value)
    {
        // Persistence is evidence about the primary prompt failure, not a new
        // owner of that failure. Keep the provider/policy error actionable and
        // attach the independently redacted observability defect for repair.
        attach_observability_error(&mut value, &persistence_error);
        return anyhow::Error::new(CommandError::new(exit::ERROR, value));
    }
    anyhow::Error::new(CommandError::new(exit::ERROR, value))
}

pub(super) fn attach_observability_error(value: &mut Value, error: &anyhow::Error) {
    if let Some(object) = value.as_object_mut() {
        let chain = format!("{error:#}");
        object.insert(
            "observability_error".to_string(),
            serde_json::json!(redact_secrets_in_text(&chain)),
        );
    }
}

fn attach_prompt_error_fields(
    value: &mut Value,
    error: &PromptResponseError,
    rendered_error: &str,
    terminal_class: burin_tui_session_core::TurnStopClass,
) {
    let Some(object) = value.as_object_mut() else {
        return;
    };
    object.insert("error".to_string(), serde_json::json!(rendered_error));
    object.insert(
        "outcome_kind".to_string(),
        serde_json::json!(outcome_kind_for_stop(terminal_class)),
    );
    object.insert(
        "terminal_class".to_string(),
        serde_json::json!(terminal_class.as_str()),
    );
    let typed_data = error
        .data
        .as_ref()
        .filter(|data| burin_tui_protocol::HarnPromptErrorData::decode(data).is_some())
        .map(redact_secrets_in_value);
    object.insert(
        "prompt_error".to_string(),
        serde_json::json!({"code": error.code, "data": typed_data}),
    );
}

#[cfg(test)]
mod prompt_error_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn error_projection_keeps_canonical_policy_facts_and_redacts_diagnostics() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1", "terminalClass": "tool_policy_rejected",
            "category": "egress_blocked", "kind": "terminal", "reason": "policy_denied",
            "origin": "local", "rule": "inference_boundary.local_only", "retryable": false,
            "futureFact": {"measured": 0}, "providerDetail": "api_key=synthetic-do-not-print"
        });
        let error = PromptResponseError::with_partial_turn(
            -32000,
            "Provider unavailable",
            Some(data.clone()),
            AgentTurn::default(),
        );
        let mut value = json!({});
        attach_prompt_error_fields(
            &mut value,
            &error,
            "Provider unavailable",
            classify_prompt_error("Provider unavailable", Some(&data)),
        );
        let projected = &value["prompt_error"]["data"];
        assert_eq!(projected["terminalClass"], "tool_policy_rejected");
        assert_eq!(projected["origin"], "local");
        assert_eq!(projected["rule"], "inference_boundary.local_only");
        assert_eq!(projected["retryable"], false);
        assert_eq!(projected["futureFact"], json!({"measured": 0}));
        assert!(!value.to_string().contains("synthetic-do-not-print"));
        let invalid = json!({"schema": "unrecognized", "terminalClass": "timeout"});
        let error = PromptResponseError::with_partial_turn(
            -32000,
            "Provider unavailable",
            Some(invalid.clone()),
            AgentTurn::default(),
        );
        attach_prompt_error_fields(
            &mut value,
            &error,
            "Provider unavailable",
            classify_prompt_error("Provider unavailable", Some(&invalid)),
        );
        assert!(value["prompt_error"]["data"].is_null());
        assert_eq!(value["terminal_class"], "generic_throw");
    }
}

pub(super) fn persist_conversation_artifacts(
    project_root: &str,
    database: &Path,
    task: &str,
    turn: &AgentTurn,
    resolved: &ResolvedModel,
    result: &Value,
) -> Result<burin_tui_util::conversation_store::ConversationArtifacts> {
    let pipeline_logs = turn
        .pipeline_logs
        .iter()
        .map(|event| ConversationPipelineLog {
            level: &event.level,
            message: &event.message,
            fields: event.fields.as_ref(),
        })
        .collect::<Vec<_>>();
    let stance_transitions = turn
        .stance_transitions
        .iter()
        .map(burin_tui_session_core::StanceTransitionEvent::to_value)
        .collect::<Vec<_>>();
    let skill_states = turn
        .skill_states
        .iter()
        .map(burin_tui_util::skill_state::SkillStateSnapshot::to_snake_value)
        .collect::<Vec<_>>();
    let tool_call_events = turn
        .tool_call_events
        .iter()
        .map(|event| ConversationToolEvent {
            tool_call_id: &event.tool_call_id,
            tool_name: &event.tool_name,
            status: &event.status,
            event: &event.event,
            raw_input: event.raw_input.as_ref(),
            raw_output: event.raw_output.as_ref(),
        })
        .collect::<Vec<_>>();
    let budget_exhausted = turn.budget_exhausted.as_ref().map(|status| {
        serde_json::json!({
            "kind": status.kind,
            "cost_usd": status.cost_usd,
        })
    });
    let result_field = |name: &str| result.get(name).and_then(Value::as_str);
    let incomplete_reason = match result.get("incomplete_reason") {
        Some(projected) => projected.as_str(),
        None => turn.incomplete_reason.as_deref(),
    };
    persist_headless_conversation(
        project_root,
        database,
        &ConversationMetadata {
            session_id: &turn.session_id,
            // Headless one-shots are not restart continuations; lineage is a
            // TUI interactive concern (bc#5342).
            parent_session_id: None,
            task,
            provider: &resolved.provider,
            model: &resolved.model_id,
            input_tokens: turn.usage_totals.input_tokens,
            output_tokens: turn.usage_totals.output_tokens,
            pipeline_logs: &pipeline_logs,
            pipeline_logs_dropped: turn.pipeline_logs_dropped,
        },
        &ConversationTurnFacts {
            stance_transitions: &stance_transitions,
            skill_states: &skill_states,
            incomplete_reason,
            end_reason: result_field("end_reason"),
            outcome_kind: result_field("outcome_kind"),
            terminal_class: result_field("terminal_class"),
            error: result_field("error"),
            budget_exhausted: budget_exhausted.as_ref(),
            terminal_outcome: turn.terminal_outcome.as_ref(),
            run_final_status: Some(run_final_status(turn, result)),
            completion_receipt: turn.completion_receipt.as_ref(),
            sandbox_policy: turn.sandbox_policy.as_ref(),
            usage_checkpoints: &turn.usage_checkpoints,
            tool_call_events: &tool_call_events,
        },
    )
}

/// How this settled turn ended, in Harn's lifecycle wire vocabulary.
///
/// The run record needs the runtime's own verdict: since harn#8167 a closed
/// session that recorded no terminal projects `status: unknown`, and closing a
/// session is not a claim about the work. Every arm below rests on something
/// positively observed about the turn, so a missing field can never read as
/// success:
///
/// - an explicit error still records failure, including prompt-error envelopes
///   that predate the settled-outcome projection;
/// - otherwise the projected `completed` field decides this fallback status.
///
/// Harn's typed terminal, when the loop sealed one, is finer than either and
/// the projection consults it first; this is the answer for a turn that
/// settled without one.
fn run_final_status(turn: &AgentTurn, result: &Value) -> &'static str {
    if result
        .get("error")
        .and_then(Value::as_str)
        .is_some_and(|error| !error.trim().is_empty())
    {
        return "failed";
    }
    if let Some(completed) = result.get("completed").and_then(Value::as_bool) {
        return if completed { "completed" } else { "failed" };
    }
    // Legacy prompt-error envelopes may lack the settled-outcome projection.
    if result.get("outcome_kind").and_then(Value::as_str).is_some() || !turn.completed {
        "failed"
    } else {
        "completed"
    }
}

fn cost_usd_micros(cost_usd: f64) -> Option<u64> {
    if !cost_usd.is_finite() || cost_usd < 0.0 {
        return None;
    }
    let micros = (cost_usd * 1_000_000.0).round();
    (micros <= u64::MAX as f64).then_some(micros as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_session_core::{StanceTransitionEvent, ToolCallEvent};
    use burin_tui_util::conversation_store::{
        persist_interactive_session_open, InteractiveConversationSeed, AGENT_TURN_EVENT_TYPE,
        USAGE_CHECKPOINT_EVENT_TYPE,
    };
    use burin_tui_util::skill_state::SkillStateSnapshot;
    use burin_tui_util::usage_store::UsageCheckpoint;
    use harn_session_store::{AppendEvent, ReadRange, SessionEventKind, SessionStore};

    use super::super::testing::{resolved_fixture, EnvGuard};

    fn test_projection(root: &Path) -> burin_tui_engine::SessionRunRecordProjection {
        burin_tui_engine::SessionRunRecordProjection::for_test(root, &root.join(".harn"))
            .expect("test session scope")
    }

    fn live_usage(totals: UsageTotals) -> burin_tui_session_core::LiveUsageSnapshot {
        burin_tui_session_core::LiveUsageSnapshot {
            checkpoint: UsageCheckpoint {
                totals,
                provider_calls: 1,
                ..Default::default()
            },
            usage_unknown_calls: Some(0),
        }
    }

    #[test]
    fn headless_settlement_does_not_modify_another_workspaces_session() {
        let owner = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let owner_path = owner.path().canonicalize().unwrap();
        let other_path = other.path().canonicalize().unwrap();
        let artifacts = persist_interactive_session_open(
            &owner_path.to_string_lossy(),
            &InteractiveConversationSeed {
                session_id: "shared-id",
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .unwrap();
        let store =
            burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path).unwrap();
        let before = futures::executor::block_on(store.describe("shared-id")).unwrap();
        let turn = AgentTurn {
            session_id: "shared-id".to_string(),
            session_projection: Some(
                burin_tui_engine::SessionRunRecordProjection::for_test(
                    &other_path,
                    &owner_path.join(".harn"),
                )
                .unwrap(),
            ),
            ..Default::default()
        };
        let error = attach_observability_artifacts(
            &other_path.to_string_lossy(),
            "task",
            &turn,
            &resolved_fixture(),
            &mut serde_json::json!({}),
        )
        .unwrap_err();
        assert!(error.to_string().contains("does not belong"));
        let after = futures::executor::block_on(store.describe("shared-id")).unwrap();
        assert_eq!(after.event_count, before.event_count);
        assert_eq!(after.project_scope, before.project_scope);
        assert_eq!(after.title, before.title);
    }

    #[test]
    fn off_catalog_model_observability_names_unknown_context_window() {
        let resolved = ResolvedModel {
            provider: "llamacpp".to_string(),
            model_id: "llama-3.1-8b-instruct".to_string(),
            ..ResolvedModel::default()
        };

        let model = model_observability(&resolved);

        assert_eq!(model["provider"], "llamacpp");
        assert_eq!(model["model_id"], "llama-3.1-8b-instruct");
        assert!(model["selected_context_window"].is_null());
    }

    #[test]
    fn conversation_artifacts_use_the_canonical_session_store() {
        let root = tempfile::tempdir().expect("tempdir");
        let resolved = resolved_fixture();
        let turn = AgentTurn {
            session_id: "sess-timeout".to_string(),
            completed: false,
            assistant_text: "partial".to_string(),
            incomplete_reason: Some("inactivity_timeout_no_response".to_string()),
            stance_transitions: vec![StanceTransitionEvent {
                phase: "execution".to_string(),
                escape_tool: "run".to_string(),
                allowed_tools: vec!["run".to_string()],
                justification: None,
                consent: None,
                reason: Some("verify".to_string()),
            }],
            skill_states: vec![SkillStateSnapshot {
                name: "rust-testing".to_string(),
                eligible: true,
                shown: true,
                loaded: true,
                allowed_tools: vec!["run".to_string()],
                iteration: Some(1),
                ..Default::default()
            }],
            budget_exhausted: Some(crate::engine_driver::BudgetExhaustedStatus {
                kind: Some("llm_cost_usd".to_string()),
                cost_usd: Some(1.25),
                ..Default::default()
            }),
            terminal_outcome: Some(serde_json::json!({"kind": "policy_stop"})),
            usage_checkpoints: vec![UsageCheckpoint {
                totals: totals(10, 4, 0, 0, 0.01),
                provider: Some("openai".to_string()),
                model: Some("gpt-5.6-luna".to_string()),
                elapsed_ms: 37,
                llm_calls: 1,
                llm_call_attempts: 1,
                ..Default::default()
            }],
            ..Default::default()
        };

        let persisted_result = serde_json::json!({
            "outcome_kind": "budget_exhausted",
            "terminal_class": "budget_exhausted",
            "error": "budget exhausted",
        });
        let artifacts = persist_conversation_artifacts(
            &root.path().to_string_lossy(),
            &burin_tui_util::session_catalog::canonical_session_store_path(
                &root.path().to_string_lossy(),
            ),
            "task",
            &turn,
            &resolved,
            &persisted_result,
        )
        .expect("persist artifacts");

        assert!(artifacts.store_path.ends_with(".harn/session-store.sqlite"));
        let catalog = burin_tui_util::session_catalog::load_project_sessions(
            &root.path().to_string_lossy(),
            10,
        )
        .expect("canonical catalog");
        assert_eq!(catalog.entries.len(), 1);
        assert_eq!(catalog.entries[0].id, "sess-timeout");
        assert_eq!(catalog.entries[0].title.as_deref(), Some("task"));

        let store = burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path)
            .expect("open canonical store");
        let events = futures::executor::block_on(store.read("sess-timeout", ReadRange::default()))
            .expect("read canonical events")
            .events;
        let checkpoint = events
            .iter()
            .find(|event| {
                event.kind
                    == (SessionEventKind::Custom {
                        custom_type: USAGE_CHECKPOINT_EVENT_TYPE.to_string(),
                    })
            })
            .expect("usage checkpoint event");
        assert_eq!(checkpoint.payload["elapsed_ms"], 37);
        let facts = events
            .iter()
            .find(|event| {
                event.kind
                    == (SessionEventKind::Custom {
                        custom_type: AGENT_TURN_EVENT_TYPE.to_string(),
                    })
            })
            .expect("agent turn event");
        assert_eq!(facts.payload["stance_transitions"][0]["escape_tool"], "run");
        assert_eq!(facts.payload["skill_states"][0]["name"], "rust-testing");
        assert_eq!(
            facts.payload["incomplete_reason"],
            "inactivity_timeout_no_response"
        );
        assert_eq!(facts.payload["budget_exhausted"]["kind"], "llm_cost_usd");
        assert_eq!(facts.payload["terminal_outcome"]["kind"], "policy_stop");
        assert_eq!(facts.payload["outcome_kind"], "budget_exhausted");
        assert_eq!(facts.payload["terminal_class"], "budget_exhausted");
        assert_eq!(facts.payload["error"], "budget exhausted");
    }

    #[test]
    fn settled_turn_materializes_and_links_harn_run_record() {
        let root = tempfile::tempdir().expect("tempdir");
        let project = root
            .path()
            .canonicalize()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let resolved = resolved_fixture();
        let artifacts = persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "sess-linked-run",
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .expect("seed runtime session");
        let store = burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path)
            .expect("open runtime store");
        for (role, text) in [("user", "task"), ("assistant", "done")] {
            futures::executor::block_on(store.append(
                "sess-linked-run",
                AppendEvent::new(
                    SessionEventKind::Message,
                    serde_json::json!({"transcript_event": {
                        "kind": "message", "role": role, "visibility": "public", "text": text,
                    }}),
                ),
            ))
            .expect("journal runtime message");
        }
        let turn = AgentTurn {
            session_id: "sess-linked-run".to_string(),
            session_projection: Some(test_projection(root.path())),
            physical_usage: Some(live_usage(totals(10, 4, 3, 2, 0.012345))),
            direct_physical_usage: Some(live_usage(totals(10, 4, 3, 2, 0.012345))),
            completed: true,
            assistant_text: "done".to_string(),
            assistant_messages: vec!["done".to_string()],
            usage_totals: totals(10, 4, 3, 2, 0.012345),
            usage_checkpoints: vec![UsageCheckpoint {
                totals: totals(10, 4, 3, 2, 0.012345),
                provider: Some("openai".to_string()),
                model: Some("gpt-5.6-luna".to_string()),
                llm_calls: 1,
                llm_call_attempts: 1,
                tool_calls: 1,
                elapsed_ms: 37,
                ..Default::default()
            }],
            llm_call_count: 1,
            tool_calls: vec!["find_flights".to_string()],
            tool_call_events: vec![
                ToolCallEvent {
                    tool_call_id: "call-flight".to_string(),
                    tool_name: "find_flights".to_string(),
                    status: "pending".to_string(),
                    event: "tool_call".to_string(),
                    assistant_message_index: 0,
                    raw_input: Some(serde_json::json!({"origin": "SFO", "destination": "YYZ"})),
                    raw_output: None,
                    error_category: None,
                    mutation_status: None,
                },
                ToolCallEvent {
                    tool_call_id: "call-flight".to_string(),
                    tool_name: "find_flights".to_string(),
                    status: "completed".to_string(),
                    event: "tool_call_update".to_string(),
                    assistant_message_index: 0,
                    raw_input: None,
                    raw_output: Some(
                        serde_json::json!({"offer_id": "off_test", "total": "278.18"}),
                    ),
                    error_category: None,
                    mutation_status: None,
                },
            ],
            wall_clock_ms: 37,
            ..Default::default()
        };
        let mut value = agent_turn_to_value(&turn, "task");

        attach_observability_artifacts(&project, "task", &turn, &resolved, &mut value)
            .expect("attach durable observability");

        let path = value["conversation_artifacts"]["run_record"]
            .as_str()
            .map(std::path::PathBuf::from)
            .expect("run record path");
        assert!(path.is_file(), "linked run record must exist");
        let record: Value =
            serde_json::from_slice(&std::fs::read(&path).expect("read linked run record"))
                .expect("decode linked run record");
        assert_eq!(record["_type"], "run");
        assert_eq!(record["id"], "sess-linked-run");
        assert_eq!(record["status"], "completed");
        assert_eq!(
            record["metadata"]["projected_from"]["source"],
            "harn.session_store.v1"
        );
        assert_eq!(
            record["metadata"]["projected_from"]["session_id"],
            "sess-linked-run"
        );
        assert_eq!(
            record["transcript"]["messages"],
            serde_json::json!([
                {"role": "user", "content": "task"},
                {"role": "assistant", "content": "done"},
            ])
        );
        let catalog = burin_tui_util::session_catalog::load_project_sessions(&project, 10)
            .expect("canonical catalog");
        assert_eq!(
            catalog.entries[0].last_run_record_path.as_deref(),
            Some(path.to_string_lossy().as_ref())
        );
        assert_eq!(catalog.entries[0].cost_usd_micros, Some(12_345));
        let usage = record["usage"].as_object().expect("projected usage");
        assert_eq!(usage["call_count"], 1);
        assert_eq!(usage["input_tokens"], 10);
        assert_eq!(usage["output_tokens"], 4);
        assert_eq!(record["tool_recordings"][0]["tool_name"], "find_flights");
        assert_eq!(record["tool_recordings"][0]["tool_use_id"], "call-flight");
        assert!(record["tool_recordings"][0]["result"]
            .as_str()
            .is_some_and(|result| result.contains("off_test")));
    }

    /// The run record's location must be recorded, not re-derived.
    ///
    /// Harn resolves its run root from `HARN_RUN_DIR`, from a persistent state
    /// root, and from an isolated per-test attempt root, and any of the three
    /// moves the record out of `<project>/.harn-runs`. The catalog used to
    /// re-derive that default path, so a relocated record read back as no
    /// record at all: a run whose own output the product could not find
    /// (bc#8966).
    ///
    /// This asserts on the stored attribute rather than on the catalog entry,
    /// because under the default layout the catalog's old guess produces the
    /// same string. Only the attribute distinguishes a measured path from a
    /// lucky one, and only this call site can write it. That also makes the
    /// test independent of where the run root happens to be, so it fails on
    /// every runner rather than only on one that relocates it.
    ///
    /// Relocating the run root for real would prove the same thing end to end,
    /// but `HARN_RUN_DIR` is process-global and the tests in this binary share
    /// one process. A test that set it redirected the records of every
    /// concurrent test into a temporary directory that then vanished. The
    /// catalog's half of the contract is held without the environment in
    /// `burin_tui_util::session_catalog`.
    #[test]
    fn the_materialized_run_record_path_is_recorded_on_the_session() {
        use burin_tui_util::session_catalog::LAST_RUN_RECORD_PATH_ATTRIBUTE;
        use harn_session_store::SessionStore;

        let root = tempfile::tempdir().expect("tempdir");
        let project = root
            .path()
            .canonicalize()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let resolved = resolved_fixture();
        let artifacts = persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id: "sess-recorded-run",
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .expect("seed runtime session");
        let turn = AgentTurn {
            session_id: "sess-recorded-run".to_string(),
            session_projection: Some(test_projection(root.path())),
            completed: true,
            assistant_text: "done".to_string(),
            assistant_messages: vec!["done".to_string()],
            wall_clock_ms: 37,
            ..Default::default()
        };
        let mut value = agent_turn_to_value(&turn, "task");

        attach_observability_artifacts(&project, "task", &turn, &resolved, &mut value)
            .expect("attach durable observability");

        let path = value["conversation_artifacts"]["run_record"]
            .as_str()
            .expect("run record path");
        let store = burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path)
            .expect("open runtime store");
        let meta = futures::executor::block_on(store.describe("sess-recorded-run"))
            .expect("describe the persisted session");
        assert_eq!(
            meta.attributes
                .get(LAST_RUN_RECORD_PATH_ATTRIBUTE)
                .and_then(serde_json::Value::as_str),
            Some(path),
        );
    }

    /// Direction control for `settled_turn_materializes_and_links_harn_run_record`:
    /// the same shape with the settle flag off must not report a finish.
    ///
    /// Without this, the linked-record test could be satisfied by stamping
    /// `completed` on every persisted turn, which is the defect harn#8167
    /// removed pointing the other way.
    #[test]
    fn an_unsettled_turn_does_not_report_a_completed_run() {
        let root = tempfile::tempdir().expect("tempdir");
        let project = root.path().to_string_lossy().into_owned();
        let resolved = resolved_fixture();
        let turn = AgentTurn {
            session_id: "sess-unsettled-run".to_string(),
            session_projection: Some(test_projection(root.path())),
            completed: false,
            incomplete_reason: Some("inactivity_timeout_no_response".to_string()),
            assistant_text: String::new(),
            assistant_messages: Vec::new(),
            wall_clock_ms: 37,
            ..Default::default()
        };
        let mut value = agent_turn_to_value(&turn, "task");

        attach_observability_artifacts(&project, "task", &turn, &resolved, &mut value)
            .expect("attach durable observability");

        let path = value["conversation_artifacts"]["run_record"]
            .as_str()
            .map(std::path::PathBuf::from)
            .expect("run record path");
        let record: Value =
            serde_json::from_slice(&std::fs::read(&path).expect("read linked run record"))
                .expect("decode linked run record");
        assert_eq!(record["status"], "failed");
    }

    #[test]
    fn completion_receipt_is_readable_from_disk_without_the_stdout_envelope() {
        for receipt in [
            Some(serde_json::json!({
                "schema": "burin.completion_receipt.v1",
                "terminal_cause": "verification_failed",
                "gate_passed": false,
                "rows": [{"requirement_id": "answer", "met": false, "evidence_refs": [-2]}],
            })),
            None,
        ] {
            let root = tempfile::tempdir().expect("tempdir");
            let project = root.path().to_string_lossy().into_owned();
            let expected = receipt.clone().unwrap_or(Value::Null);
            let turn = AgentTurn {
                session_id: "receipt-disk-proof".to_string(),
                session_projection: Some(test_projection(root.path())),
                completion_receipt: receipt,
                ..Default::default()
            };
            let mut envelope = agent_turn_to_value(&turn, "Inspect the result");
            assert_eq!(envelope.get("completion_receipt"), Some(&expected));
            attach_observability_artifacts(
                &project,
                "Inspect the result",
                &turn,
                &resolved_fixture(),
                &mut envelope,
            )
            .expect("persist the headless turn");
            let path = std::path::PathBuf::from(
                envelope["conversation_artifacts"]["run_record"]
                    .as_str()
                    .expect("record path"),
            );
            drop(envelope);
            for reproject in [false, true] {
                if reproject {
                    turn.session_projection
                        .as_ref()
                        .unwrap()
                        .project("receipt-disk-proof")
                        .expect("reproject from the durable session alone");
                }
                let record: Value =
                    serde_json::from_slice(&std::fs::read(&path).expect("read the durable record"))
                        .expect("decode record");
                assert_eq!(
                    record["metadata"].get("completion_receipt"),
                    Some(&expected)
                );
            }
        }
    }

    #[test]
    fn settled_turn_does_not_duplicate_harn_authored_run_evidence() {
        let root = tempfile::tempdir().expect("tempdir");
        let project = root
            .path()
            .canonicalize()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let session_id = "sess-harn-authored-evidence";
        let artifacts = persist_interactive_session_open(
            &project,
            &InteractiveConversationSeed {
                session_id,
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt-5.6-luna",
                source: "test",
            },
        )
        .expect("seed canonical Harn session");
        let store = burin_tui_util::session_catalog::open_canonical_store(&artifacts.store_path)
            .expect("open canonical store");
        futures::executor::block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: "llm_call".to_string(),
                },
                serde_json::json!({
                    "transcript_event": {
                        "kind": "llm_call",
                        "metadata": {
                            "input_tokens": 10,
                            "output_tokens": 4,
                            "cache_read_tokens": 3,
                            "cache_write_tokens": 2,
                            "cost_usd": 0.012345,
                            "provider": "openai",
                            "model": "gpt-5.6-luna",
                            "provider_attempts": {"total": 1},
                        },
                    },
                }),
            ),
        ))
        .expect("append Harn-authored LLM evidence");
        futures::executor::block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::ToolCall,
                serde_json::json!({
                    "transcript_event": {
                        "kind": "tool_call",
                        "metadata": {
                            "tool_call_id": "call-flight",
                            "tool_name": "find_flights",
                            "status": "pending",
                            "raw_input": {"origin": "SFO", "destination": "YYZ"},
                        },
                    },
                }),
            ),
        ))
        .expect("append Harn-authored tool start");
        futures::executor::block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: "tool_call_update".to_string(),
                },
                serde_json::json!({
                    "transcript_event": {
                        "kind": "tool_call_update",
                        "metadata": {
                            "tool_call_id": "call-flight",
                            "tool_name": "find_flights",
                            "status": "completed",
                            "raw_output": {"offer_id": "off_test"},
                        },
                    },
                }),
            ),
        ))
        .expect("append Harn-authored tool terminal");

        let turn = AgentTurn {
            session_id: session_id.to_string(),
            session_projection: Some(test_projection(root.path())),
            completed: true,
            assistant_text: "done".to_string(),
            assistant_messages: vec!["done".to_string()],
            usage_totals: totals(10, 4, 3, 2, 0.012345),
            usage_checkpoints: vec![UsageCheckpoint {
                totals: totals(10, 4, 3, 2, 0.012345),
                provider: Some("openai".to_string()),
                model: Some("gpt-5.6-luna".to_string()),
                llm_calls: 1,
                llm_call_attempts: 1,
                tool_calls: 1,
                ..Default::default()
            }],
            llm_call_count: 1,
            tool_calls: vec!["find_flights".to_string()],
            tool_call_events: vec![
                ToolCallEvent {
                    tool_call_id: "call-flight".to_string(),
                    tool_name: "find_flights".to_string(),
                    status: "pending".to_string(),
                    event: "tool_call".to_string(),
                    assistant_message_index: 0,
                    raw_input: Some(serde_json::json!({"origin": "SFO", "destination": "YYZ"})),
                    raw_output: None,
                    error_category: None,
                    mutation_status: None,
                },
                ToolCallEvent {
                    tool_call_id: "call-flight".to_string(),
                    tool_name: "find_flights".to_string(),
                    status: "completed".to_string(),
                    event: "tool_call_update".to_string(),
                    assistant_message_index: 0,
                    raw_input: None,
                    raw_output: Some(serde_json::json!({"offer_id": "off_test"})),
                    error_category: None,
                    mutation_status: None,
                },
            ],
            ..Default::default()
        };
        let mut value = agent_turn_to_value(&turn, "task");
        attach_observability_artifacts(&project, "task", &turn, &resolved_fixture(), &mut value)
            .expect("settle Harn-authored evidence");

        let record: Value = serde_json::from_slice(
            &std::fs::read(
                value["conversation_artifacts"]["run_record"]
                    .as_str()
                    .unwrap(),
            )
            .expect("read run record"),
        )
        .expect("decode run record");
        assert_eq!(record["usage"]["call_count"], 1);
        assert_eq!(record["usage"]["input_tokens"], 10);
        assert_eq!(record["usage"]["cost_usd"], 0.012345);
        assert_eq!(record["tool_recordings"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn prompt_error_artifacts_preserve_typed_class() {
        let root = tempfile::tempdir().expect("tempdir");
        let resolved = resolved_fixture();
        let sandbox_policy = serde_json::json!({
            "schema": "burin.sandbox_policy.v1",
            "profile": {
                "selected": "worktree",
                "effective": "worktree",
                "confinement": "best-effort"
            }
        });
        // The preflight's account rides the failure envelope too: a run that
        // died in the loop is exactly where a reader asks whether the
        // preflight measured anything, and an `unmeasured` there with its
        // reason is the answer bc#8865 asked for.
        let build_preflight = serde_json::json!({
            "schema": "burin.build_preflight.v1",
            "compiler_wrapper": {"state": "unmeasured", "reason": "no confinement backend"},
            "output_directory": {"state": "unmeasured", "reason": "no confinement backend"}
        });
        let error_data = serde_json::json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "tool_policy_rejected",
        });
        let error = PromptResponseError::with_partial_turn(
            -32_000,
            "provider rate limit 429 in /tmp/run-429/result",
            Some(error_data.clone()),
            AgentTurn {
                session_id: "sess-prompt-error".to_string(),
                session_projection: Some(test_projection(root.path())),
                physical_usage: Some(live_usage(totals(10, 4, 0, 0, 0.0))),
                direct_physical_usage: Some(live_usage(totals(10, 4, 0, 0, 0.0))),
                assistant_text: "partial answer".to_string(),
                assistant_messages: vec!["partial answer".to_string()],
                llm_call_count: 1,
                usage_totals: UsageTotals {
                    input_tokens: 10,
                    output_tokens: 4,
                    ..Default::default()
                },
                usage_checkpoints: vec![UsageCheckpoint {
                    totals: totals(10, 4, 0, 0, 0.0),
                    provider: Some("openai".to_string()),
                    model: Some("fixture".to_string()),
                    llm_calls: 1,
                    provider_calls: 1,
                    llm_call_attempts: 1,
                    ..Default::default()
                }],
                wall_clock_ms: 37,
                completed: false,
                incomplete_reason: Some("prompt_error".to_string()),
                sandbox_policy: Some(sandbox_policy.clone()),
                build_preflight: Some(build_preflight.clone()),
                ..Default::default()
            },
        );

        let _guard = EnvGuard::new(&["BURIN_HEADLESS_USAGE_STORE"]);
        std::env::set_var("BURIN_HEADLESS_USAGE_STORE", "1");
        let command_error = settle_prompt_turn(
            &root.path().to_string_lossy(),
            "task",
            &resolved,
            None,
            Err(anyhow::Error::new(error)),
        )
        .expect_err("prompt error must remain a command failure")
        .downcast::<CommandError>()
        .expect("structured command error");
        assert_eq!(command_error.value["assistant_text"], "partial answer");
        assert_eq!(command_error.value["sandbox_policy"], sandbox_policy);
        assert_eq!(command_error.value["build_preflight"], build_preflight);
        assert_eq!(
            command_error.value["terminal_class"],
            "tool_policy_rejected"
        );
        assert_eq!(command_error.value["prompt_error"]["data"], error_data);
        let session_store_path = command_error.value["conversation_artifacts"]["session_store"]
            .as_str()
            .expect("session store path");
        assert!(std::path::Path::new(session_store_path).is_file());
        let project = root.path().canonicalize().unwrap();
        let catalog =
            burin_tui_util::session_catalog::load_project_sessions(&project.to_string_lossy(), 10)
                .expect("canonical catalog");
        assert_eq!(catalog.entries[0].id, "sess-prompt-error");
        assert_eq!(catalog.entries[0].token_count, Some(14));
        let store = burin_tui_util::session_catalog::open_canonical_store(session_store_path)
            .expect("open canonical store");
        let facts =
            futures::executor::block_on(store.read("sess-prompt-error", ReadRange::default()))
                .expect("read canonical events")
                .events
                .into_iter()
                .find(|event| {
                    event.kind
                        == (SessionEventKind::Custom {
                            custom_type: AGENT_TURN_EVENT_TYPE.to_string(),
                        })
                })
                .expect("prompt failure agent facts");
        assert_eq!(facts.payload["incomplete_reason"], "prompt_error");
        assert_eq!(facts.payload["sandbox_policy"], sandbox_policy);
        assert_eq!(command_error.value["outcome_kind"], "loop_exit_untagged");
        assert_eq!(
            facts.payload["outcome_kind"],
            command_error.value["outcome_kind"]
        );
        assert_eq!(facts.payload["terminal_class"], "tool_policy_rejected");
        assert!(facts.payload["error"]
            .as_str()
            .is_some_and(|error| error.contains("provider rate limit")));
        let usage_path = burin_tui_util::usage_store::project_usage_store_path(root.path());
        let usage = burin_tui_util::usage_store::read_records(usage_path).expect("usage records");
        assert_eq!(usage.len(), 1);
        assert_eq!(usage[0].session_id, "sess-prompt-error");
        assert_eq!(usage[0].input_tokens, Some(10));
        assert_eq!(usage[0].output_tokens, Some(4));
    }

    #[test]
    fn observability_failure_never_masks_primary_prompt_error() {
        let root = tempfile::tempdir().expect("tempdir");
        let error = PromptResponseError::with_partial_turn(
            -32_000,
            "credential resolution failed before provider dispatch",
            None,
            AgentTurn {
                session_id: "sess-unattributed-failure".to_string(),
                session_projection: Some(test_projection(root.path())),
                llm_call_count: 1,
                usage_checkpoints: vec![UsageCheckpoint {
                    llm_calls: 1,
                    llm_call_attempts: 1,
                    ..Default::default()
                }],
                completed: false,
                incomplete_reason: Some("prompt_error".to_string()),
                ..Default::default()
            },
        );

        let command_error = settle_prompt_turn(
            &root.path().to_string_lossy(),
            "task",
            &resolved_fixture(),
            None,
            Err(anyhow::Error::new(error)),
        )
        .expect_err("prompt error must remain a command failure")
        .downcast::<CommandError>()
        .expect("structured primary error");

        assert_eq!(
            command_error.value["error"],
            "session/prompt error [-32000]: credential resolution failed before provider dispatch"
        );
        assert!(
            command_error.value["observability_error"]
                .as_str()
                .is_some_and(|error| error.contains("needs a provider and model")),
            "unexpected observability error: {}",
            command_error.value["observability_error"]
        );
    }

    #[test]
    fn headless_usage_append_requires_opt_in_flag() {
        let _guard = EnvGuard::new(&["BURIN_HEADLESS_USAGE_STORE"]);
        let dir = tempfile::tempdir().expect("tempdir");
        let resolved = ResolvedModel {
            provider: "openrouter".to_string(),
            model_id: "qwen".to_string(),
            tool_format: None,
            context_window: None,
            runtime_context_window: None,
            ..ResolvedModel::default()
        };
        let turn = AgentTurn {
            session_id: "sess-headless".to_string(),
            usage_totals: UsageTotals {
                input_tokens: 500,
                output_tokens: 125,
                cache_read_tokens: 30,
                cache_write_tokens: 10,
                cost_usd: 0.05,
                ..Default::default()
            },
            ..Default::default()
        };
        let path = burin_tui_util::usage_store::project_usage_store_path(dir.path());

        append_headless_usage_if_enabled(&dir.path().to_string_lossy(), &turn, &resolved);
        assert!(!path.exists(), "unset flag must not write usage");

        std::env::set_var("BURIN_HEADLESS_USAGE_STORE", "1");
        append_headless_usage_if_enabled(&dir.path().to_string_lossy(), &turn, &resolved);

        let records = burin_tui_util::usage_store::read_records(path).expect("records");
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].session_id, "sess-headless");
        assert_eq!(records[0].provider, "openrouter");
        assert_eq!(records[0].model, "qwen");
        assert_eq!(records[0].input_tokens, Some(500));
        assert_eq!(records[0].output_tokens, Some(125));
        assert_eq!(records[0].cache_read_tokens, Some(30));
        assert_eq!(records[0].cache_write_tokens, Some(10));
        assert!((records[0].known_cost_usd - 0.05).abs() < 1e-9);
        assert_eq!(records[0].cost_usd, None);
    }

    #[test]
    fn usage_records_preserve_iteration_routes_and_deltas() {
        let resolved = ResolvedModel {
            provider: "openrouter".to_string(),
            model_id: "qwen".to_string(),
            tool_format: None,
            context_window: None,
            runtime_context_window: None,
            ..ResolvedModel::default()
        };
        let turn = AgentTurn {
            session_id: "sess-headless".to_string(),
            usage_totals: totals(500, 125, 30, 10, 0.05),
            usage_checkpoints: vec![
                UsageCheckpoint {
                    totals: totals(200, 50, 10, 4, 0.02),
                    provider: Some("llamacpp".to_string()),
                    model: Some("qwen-local".to_string()),
                    serving_base_url: Some("http://127.0.0.1:8080/v1".to_string()),
                    inference_boundary_rule: Some("inference_boundary.local_runtime".to_string()),
                    cache_supported: Some(false),
                    ..Default::default()
                },
                UsageCheckpoint {
                    totals: totals(500, 125, 30, 10, 0.05),
                    provider: Some("openrouter".to_string()),
                    model: Some("qwen".to_string()),
                    serving_base_url: Some("https://openrouter.ai/api/v1".to_string()),
                    inference_boundary_rule: Some("inference_boundary.any_hosted".to_string()),
                    cache_supported: Some(true),
                    ..Default::default()
                },
            ],
            ..Default::default()
        };

        let records = headless_usage_records(42, &turn, &resolved);

        assert_eq!(records.len(), 2);
        assert_eq!(records[0].provider, "llamacpp");
        assert_eq!(records[0].model, "qwen-local");
        assert_eq!(
            records[0].serving_base_url.as_deref(),
            Some("http://127.0.0.1:8080/v1")
        );
        assert_eq!(records[0].cache_supported, Some(false));
        assert_eq!(
            records[0].inference_boundary_rule.as_deref(),
            Some("inference_boundary.local_runtime")
        );
        assert_eq!(records[0].input_tokens, Some(200));
        assert_eq!(records[1].provider, "openrouter");
        assert_eq!(records[1].model, "qwen");
        assert_eq!(
            records[1].serving_base_url.as_deref(),
            Some("https://openrouter.ai/api/v1")
        );
        assert_eq!(records[1].cache_supported, Some(true));
        assert_eq!(
            records[1].inference_boundary_rule.as_deref(),
            Some("inference_boundary.any_hosted")
        );
        assert_eq!(records[1].input_tokens, Some(300));
        assert_eq!(records[1].output_tokens, Some(75));
        assert_eq!(records[1].cache_read_tokens, Some(20));
        assert_eq!(records[1].cache_write_tokens, Some(6));
        assert!((records[1].known_cost_usd - 0.03).abs() < 1e-9);
        assert_eq!(records[1].cost_usd, None);
    }

    fn totals(input: u64, output: u64, read: u64, write: u64, cost: f64) -> UsageTotals {
        UsageTotals {
            input_tokens: input,
            output_tokens: output,
            cache_read_tokens: read,
            cache_write_tokens: write,
            cost_usd: cost,
            ..Default::default()
        }
    }
}

#[cfg(test)]
#[path = "observability_persistence_tests.rs"]
mod persistence_tests;
