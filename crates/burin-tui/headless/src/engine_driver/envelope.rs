//! The `--print-json` turn envelope.
//!
//! One owner for the shape a headless reader consumes, split out of
//! `engine_driver` so the driver holds the run and this holds the rendering.
//! Every key here is a fact the turn already carries; nothing is derived from
//! model text. One key is composed rather than copied: `completed` answers a
//! different question from the driver's own settle flag, and `envelope_completed`
//! owns that composition.

use std::collections::{BTreeSet, HashMap};

use serde_json::{json, Map, Value};

use burin_tui_session_core::tool_call_dedup_key;

use crate::terminal_outcome::{completion_veto_reason, envelope_completed};

use super::{
    AgentTurn, PipelineLogEvent, ProviderCallAttempt, SkillStateSnapshot, StanceTransitionEvent,
    ToolCallEvent,
};

/// Project the diagnostic lifecycle stream into one readable record per
/// logical action.
///
/// Harn remains the lifecycle owner: this does not parse model text or invent
/// tool semantics. It only coalesces Harn's already-decoded pending/progress/
/// terminal frames by canonical call id, carrying the latest status and the
/// input/output facts onto one stable row. `tool_call_events` stays in the
/// envelope for wire-level diagnostics; ordinary readers can consume this
/// projection without reconstructing it.
fn readable_transcript(turn: &AgentTurn) -> Value {
    let mut tool_calls: Vec<Map<String, Value>> = Vec::new();
    let mut tool_call_indexes: HashMap<String, usize> = HashMap::new();

    for event in &turn.tool_call_events {
        let key = tool_call_dedup_key(&event.tool_call_id).to_string();
        let index = *tool_call_indexes.entry(key.clone()).or_insert_with(|| {
            let index = tool_calls.len();
            tool_calls.push(Map::from_iter([
                ("id".to_string(), json!(key)),
                ("name".to_string(), json!(event.tool_name)),
                ("status".to_string(), json!(event.status)),
            ]));
            index
        });
        let call = &mut tool_calls[index];
        call.insert("name".to_string(), json!(event.tool_name));
        call.insert("status".to_string(), json!(event.status));
        if let Some(input) = &event.raw_input {
            call.insert("input".to_string(), input.clone());
        }
        if let Some(output) = &event.raw_output {
            call.insert("output".to_string(), output.clone());
        }
        if let Some(error) = &event.error_category {
            call.insert("error".to_string(), json!(error));
        }
    }

    json!({
        "assistant_messages": turn.assistant_messages,
        "tool_calls": tool_calls,
    })
}

/// Why this run did not finish the work, or `None` when it did.
///
/// Two sources, in priority order. A terminal that ended the turn early already
/// names itself, and that reason is the more specific fact. When nothing ended
/// the turn early but the declared verifier vetoed the completion flag, the veto
/// is the reason — otherwise the envelope publishes `completed: false` beside a
/// null reason, which sends the reader to look for a terminal that is not there.
fn incomplete_reason(turn: &AgentTurn) -> Option<String> {
    if let Some(reason) = turn.incomplete_reason.clone() {
        return Some(reason);
    }
    completion_veto_reason(turn.completion_receipt.as_ref()).map(str::to_string)
}

/// Serialize an [`AgentTurn`] into the headless result shape.
pub fn agent_turn_to_value(turn: &AgentTurn, task: &str) -> Value {
    let tool_call_events: Vec<Value> = turn
        .tool_call_events
        .iter()
        .map(ToolCallEvent::to_value)
        .collect();
    let stance_transitions: Vec<Value> = turn
        .stance_transitions
        .iter()
        .map(StanceTransitionEvent::to_value)
        .collect();
    let skill_states: Vec<Value> = turn
        .skill_states
        .iter()
        .map(SkillStateSnapshot::to_snake_value)
        .collect();
    let pipeline_logs: Vec<Value> = turn
        .pipeline_logs
        .iter()
        .map(PipelineLogEvent::to_value)
        .collect();
    let budget_exhausted = turn.budget_exhausted.as_ref().map(|status| {
        let mut value = json!({
            "kind": status.kind,
            "cost_usd": status.cost_usd,
        });
        if let Some(spent) = status.session_cost_usd {
            value["session_cost_usd"] = json!(spent);
        }
        value
    });
    // Per-run usage/cost/timing rollup. Tokens + cost come from this run's own
    // in-memory `iteration_end` accumulator (NOT a shared `events.sqlite` read,
    // which interleaves across runs); wall/TTFT are driver-measured for THIS
    // turn. `ttft_ms` records first model-originated content OR first
    // dispatchable tool call, because coding-agent turns often act before they
    // speak. `llm_calls` is the count of completed `iteration_end` events (loop
    // iterations). `llm_call_attempts` counts observed `llm_call_log`
    // invocations when present, then preserves existing retry, completed-call,
    // and output lower bounds for older or incomplete event streams.
    // `iteration_attempts` counts every iteration the loop OPENED
    // (`iteration_start`), so a turn that wedges after the pre-flight
    // classification call reports `iteration_attempts >= 1` while
    // `llm_calls == 0` — exposing the wedge instead of masking it as a no-op.
    // When Harn's typed live projection reports retries,
    // `llm_call_attempts` is the genuine provider-request count and the typed
    // breakdown explains why the extra requests happened.
    let mut usage = json!({
        "cost_and_token_coverage": "iteration_events_only",
        "input_tokens": turn.usage_totals.input_tokens,
        "output_tokens": turn.usage_totals.output_tokens,
        "cache_read_tokens": turn.usage_totals.cache_read_tokens,
        "cache_write_tokens": turn.usage_totals.cache_write_tokens,
        // Null when Harn could not price every call: the priced floor lives in
        // `known_cost_usd` so a partial sum never reads as the run's total.
        "cost_usd": (!turn.usage_totals.cost_is_floor).then_some(turn.usage_totals.cost_usd),
        "known_cost_usd": turn.usage_totals.cost_usd,
        "llm_calls": turn.llm_call_count,
        "llm_call_attempts": turn.observed_llm_call_attempts(),
        "iteration_attempts": turn.iteration_attempts,
        "wall_clock_ms": turn.wall_clock_ms,
        "ttft_ms": turn.ttft_ms,
    });
    if !turn.inference_speeds.is_empty() {
        usage["inference_speed"] = Value::Array(
            turn.inference_speeds
                .iter()
                .map(|speed| {
                    json!({
                        "call_id": speed.call_id,
                        "provider": speed.provider,
                        "model": speed.model,
                        "time_to_first_token_ms": speed.time_to_first_token_ms,
                        "output_tokens": speed.output_tokens,
                        "output_tokens_per_second": speed.output_tokens_per_second,
                        "token_source": speed.token_source,
                    })
                })
                .collect(),
        );
    }
    if !turn.provider_call_attempts.is_empty() {
        usage["provider_call_attempts"] = Value::Array(
            turn.provider_call_attempts
                .iter()
                .map(ProviderCallAttempt::to_value)
                .collect(),
        );
    }
    if !turn.delegated_usage.is_empty() {
        usage["delegated"] = turn.delegated_usage.to_value();
    }
    // `cost_usd` and the token counts above are the lead agent alone: children
    // (diff readers, verifier votes) are accounted under `delegated`. These
    // rollups use observed ledgers until final persistence replaces the lead
    // cost with Harn's complete run record. `requested_models` names the routes
    // requested; a provider may serve a different identity, which no event reports.
    let (delegated_cost, delegated_floor) = turn.delegated_usage.cost_totals();
    let total_cost = turn.usage_totals.cost_usd + delegated_cost;
    usage["total_known_cost_usd"] = json!(total_cost);
    usage["total_cost_usd"] =
        json!((!turn.usage_totals.cost_is_floor && !delegated_floor).then_some(total_cost));
    let models: BTreeSet<&str> = turn
        .provider_call_attempts
        .iter()
        .filter_map(|attempt| attempt.requested_model.as_deref())
        .chain(turn.delegated_usage.requested_models())
        .collect();
    usage["requested_models"] = json!(models);
    if let (Some(usage), Some(attempts)) = (usage.as_object_mut(), turn.provider_attempts) {
        usage.insert("provider_attempts".to_string(), attempts.to_value());
    }
    let mut value = json!({
        "task": task,
        "session_id": turn.session_id,
        "session_close": turn.session_close,
        "session_mode_id": turn.session_mode_id,
        "assistant_text": turn.assistant_text,
        "assistant_messages": turn.assistant_messages,
        // Human-facing projection: one assistant message per provider
        // iteration and one row per logical tool call. Consumers that only
        // need "what happened" do not need to reconstruct lifecycle frames.
        "transcript": readable_transcript(turn),
        // NOT `turn.completed`. That field answers "did the turn settle";
        // this one answers "did the run finish the work", and a declared
        // verifier that did not pass vetoes it. See `envelope_completed`.
        "completed": envelope_completed(turn.completed, turn.completion_receipt.as_ref()),
        "tool_calls": turn.tool_calls,
        "tool_call_events": tool_call_events,
        "logs": pipeline_logs,
        "logs_dropped": turn.pipeline_logs_dropped,
        "stance_transitions": stance_transitions,
        "skill_states": skill_states,
        "control_requests": turn.control_requests,
        // Receipts for declared mid-run stop/steer control events. `null` when
        // the run declared none. An eval `verify` reads `control_events.fired`
        // to prove the control was actually SENT and `control_events.unfired`
        // to prove none was silently dropped — the terminal field alone cannot
        // separate "stopped on request" from "never got that far".
        "control_events": turn.control_events.clone().unwrap_or(Value::Null),
        "host_requests": turn.host_requests,
        // How many quiet-stretch windows the drain spent waiting on a tool call
        // the agent had issued. Reported always, including as 0, so a reader
        // can tell "the window was never reached" from "the field is not
        // written on this path".
        "tool_call_inactivity_extensions": turn.tool_call_inactivity_extensions,
        "prompt_result": turn.prompt_result.clone().unwrap_or(Value::Null),
        "runtime_result": turn.runtime_result.clone().unwrap_or(Value::Null),
        // The RESOLVED feature-flag map the executing pipeline actually applied
        // (flag key -> resolved variant). `null` when the pipeline reported none.
        // The eval harness asserts requested-armed-flags ⊆ this map, so a stale
        // pipeline that silently drops an armed flag is caught as an infra-skip
        // rather than mis-scored as a model FAIL (kills the silent-flag-omission
        // measurement-validity class).
        "resolved_flags": turn.resolved_flags.clone().unwrap_or(Value::Null),
        // The RUN FEATURE AUDIT TRAIL source (flag-eval records + expected-active
        // manifest) the pipeline reported when `agent.feature_audit_trail` was ON.
        // `null` when the flag was OFF (the default). A post-run reader audits this
        // against the trial's firing signals so an expected-but-off or
        // resolved-on-but-never-fired feature is caught instead of read as a plain
        // model FAIL (kills the inert-feature-believed-active class).
        "feature_audit": turn.feature_audit.clone().unwrap_or(Value::Null),
        // The concurrent-agent START-GATE decision (`agent.peer_coordination`):
        // `{active, verdict, worktree_path, peer_count, elapsed_ms, session_id}`.
        // Emitted for EVERY verdict including `disabled`, because the gate's own
        // decision is otherwise unobservable — a reader can only infer it from
        // lease files and worktree side effects, and a pivot that moves the lease
        // without moving the agent then reads exactly like a working pivot.
        // `null` only when the pipeline never reached the gate at all.
        "peer_coordination": turn.peer_coordination.clone().unwrap_or(Value::Null),
        // Why Harn convicted this run of not doing the work, with the tally that
        // justified it. `terminal.kind` reads `completion_unverified` for
        // several unrelated stops; this names which one, and is `null` whenever
        // the rule did not fire.
        "abandonment": turn.abandonment.clone().unwrap_or(Value::Null),
        // THE PRODUCT'S OWN ANSWER to what ended the run and what closed each
        // acceptance row (`burin.completion_receipt.v1`). Every row states the
        // command that closes it and a tri-state `met`: `null` there means NOT
        // MEASURED, not closed. `null` for the whole object only when the
        // completion gate never reached a decision — a rejected run still
        // produces a receipt, with `product_session.passed` false.
        "completion_receipt": turn.completion_receipt.clone().unwrap_or(Value::Null),
        // The census of what reached the model this turn
        // (`burin.context_assembly_receipt.v1`): each guidance file by path and
        // size with whether the budget delivered it, each context layer's size,
        // and the tool-catalog counts. Sizes only, never bodies — this envelope
        // is not a private prompt channel. `null` means no turn published one.
        "context_assembly": turn.context_assembly.clone().unwrap_or(Value::Null),
        // WHICH PIPELINES TREE THIS RUN LOADED (`burin.pipeline_root_provenance.v1`),
        // taken from the startup pin rather than resolved a second time here.
        // Resolution picks one of six candidates in precedence order and a
        // selector naming an invalid directory is SKIPPED, not refused, so a
        // caller that believes it pinned a tree can silently get another one.
        // `ignored_selectors` is what makes that skip visible after the fact.
        // `null` means the run never reached the pin. See bc#8736.
        "pipeline_root": pipeline_root_provenance(turn),
        "phase_progress": {
            "clock": "session_prompt",
            "events": turn.phase_progress,
            "dropped": turn.phase_progress_dropped,
        },
        // The turn's own reason when something ended it early, and otherwise
        // the verifier's veto: a run that settled cleanly and still reads
        // `completed: false` must say why, or the flag is an unexplained no.
        // The terminal's reason wins where both exist, because it names what
        // actually stopped the run; the veto explains a run nothing stopped.
        "incomplete_reason": incomplete_reason(turn),
        "late_terminal": turn.late_terminal,
        "budget_exhausted": budget_exhausted.unwrap_or(Value::Null),
        // ACP collapses policy stops to `end_turn`; preserve Harn's typed truth.
        "terminal": turn.terminal_outcome.clone().unwrap_or(Value::Null),
        "usage": usage,
        // The escalation receipt (`burin.escalation_receipt.v1`) when the
        // confidence-calibrated ladder fired this run: structured cost-saved
        // telemetry (`cost.dollars_saved_usd` vs all-frontier),
        // `turns_before_escalation`, `from_model`/`to_model`, and convergence
        // status. `null` when the run stayed on the cheap tier (the common,
        // moat-proving case). The portal/meter ingest this stable blob.
        "escalation_receipt": turn.escalation_receipt.clone().unwrap_or(Value::Null),
    });
    if let Some(object) = value.as_object_mut() {
        if let Some(outcome) = &turn.goal_outcome {
            object.insert("goal_outcome".to_string(), outcome.clone());
        }
        if !turn.session_goal_observations.is_empty() {
            object.insert(
                "session_goal_observations".to_string(),
                json!(turn.session_goal_observations),
            );
        }
        if let Some(receipt) = turn.authority_receipt.as_ref() {
            object.insert("authority_receipt".to_string(), receipt.clone());
        }
        if let Some(ceiling) = turn.spend_ceiling.as_ref() {
            object.insert("spend_ceiling".to_string(), ceiling.clone());
        }
        if let Some(policy) = turn.sandbox_policy.as_ref() {
            object.insert("sandbox_policy".to_string(), policy.clone());
        }
        if let Some(preflight) = turn.build_preflight.as_ref() {
            object.insert("build_preflight".to_string(), preflight.clone());
        }
        if let Some(applications) = turn.compiler_wrapper_applications.as_ref() {
            object.insert(
                "compiler_wrapper_applications".to_string(),
                json!(applications),
            );
        }
        if let Some(startup) = turn.python_environment_startup.as_ref() {
            object.insert("python_environment_startup".to_string(), startup.clone());
        }
        if let Some(clock) = turn.startup_timing.as_ref() {
            object.insert(
                "startup_phase_receipt".to_string(),
                json!({
                    "schema": "burin.startup_phase_receipt.v1",
                    "source": {
                        "revision": burin_tui_util::product_info::git_sha(),
                        "dirty": burin_tui_util::product_info::is_dirty(),
                        "harn_revision": burin_tui_util::product_info::linked_harn().revision,
                        "harn_version": burin_tui_util::product_info::linked_harn().version,
                        "build_profile": burin_tui_util::product_info::build_profile(),
                    },
                    "process_clock": clock,
                    "workspace_index": {
                        "observed": turn.workspace_index_preparation.is_some(),
                        "preparation": turn.workspace_index_preparation,
                    },
                    "pending_phase": pending_startup_phase(turn),
                    "first_model_attempt": {
                        "reached": turn.observed_provider_requests().map(|count| count > 0),
                        "attempt_count_lower_bound": turn.observed_provider_requests(),
                        "dispatch_observation": turn.first_provider_dispatch,
                        "observation_clock": "session_prompt",
                        "observation_is_dispatch_upper_bound": true,
                    },
                    "latest_preparation_observation": turn.phase_progress.last(),
                    "preparation_observations_dropped": turn.phase_progress_dropped,
                }),
            );
        }
        if let Some(policy) = turn.environment_policy.as_ref() {
            object.insert("environment_policy".to_string(), policy.clone());
        }
        if let Some(path) = turn.authority_receipt_path.as_ref() {
            object.insert("authority_receipt_path".to_string(), json!(path));
        }
    }
    value
}

fn pending_startup_phase(turn: &AgentTurn) -> Value {
    if turn
        .observed_provider_requests()
        .is_some_and(|count| count > 0)
    {
        return Value::Null;
    }
    if turn
        .workspace_index_preparation
        .as_ref()
        .is_some_and(|index| !index.foreground_completed)
    {
        return json!({"name": "workspace_index", "observation": turn.workspace_index_preparation});
    }
    let mut phases = BTreeSet::new();
    for observation in turn.phase_progress.iter().rev() {
        let progress = &observation["progress"];
        let Some(phase) = progress["phase"].as_str() else {
            continue;
        };
        if !phases.insert(phase) {
            continue;
        }
        if matches!(
            progress["data"]["state"].as_str(),
            Some("started" | "advancing")
        ) {
            return json!({"name": phase, "observation": observation});
        }
    }
    json!({"name": null, "observed": false})
}

/// Project the recorded pipeline-root provenance into the envelope.
fn pipeline_root_provenance(turn: &AgentTurn) -> Value {
    let Some(found) = turn.pipeline_root.as_ref() else {
        return Value::Null;
    };
    serde_json::json!({
        "schema": burin_tui_util::paths::PIPELINE_ROOT_PROVENANCE_SCHEMA,
        "root": found.root.display().to_string(),
        "runtime_package": burin_tui_util::runtime_package::RuntimePackage::selected_projection_for(&found.root),
        "source": found.source.as_str(),
        // The entry file when it lives in no tree, so `root` alone can never
        // be read as "this is what ran". Null in the ordinary case, where the
        // entry point is `root`'s own `mode/auto.harn`.
        "executed_pipeline": found
            .executed_pipeline
            .as_ref()
            .map(|file| Value::from(file.display().to_string()))
            .unwrap_or(Value::Null),
        "ignored_selectors": found
            .ignored_selectors
            .iter()
            .map(|ignored| serde_json::json!({
                "name": ignored.name,
                "value": ignored.value,
                "reason": ignored.reason,
            }))
            .collect::<Vec<_>>(),
    })
}
