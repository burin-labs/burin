//! Headless one-shot persist: metadata and Harn run evidence.

use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result};
use futures::executor::block_on;
use harn_session_store::{
    AppendEvent, ReadRange, SessionEventKind, SessionStore, StoreError, StoredEvent, UpdateSession,
};
use serde_json::Value;

use super::metadata::{title_from_task, upsert_metadata};
use super::{
    ConversationArtifacts, ConversationMetadata, ConversationToolEvent, ConversationTurnFacts,
    AGENT_TURN_EVENT_TYPE, USAGE_CHECKPOINT_EVENT_TYPE,
};
use crate::secret_redaction::{redact_secrets_in_text, redact_secrets_in_value};
use crate::session_catalog::open_canonical_store;
use crate::usage_store::UsageCheckpoint;

/// Persist one headless turn's metadata and already-reduced agent facts.
///
/// Progressive usage checkpoints are separate ordered canonical events, then
/// the terminal turn projection records stance, skill, and outcome facts. This
/// keeps the Harn session store authoritative without reviving the retired
/// snapshot/NDJSON persistence system.
pub fn persist_headless_conversation(
    project_root: &str,
    database: &Path,
    record: &ConversationMetadata<'_>,
    facts: &ConversationTurnFacts<'_>,
) -> Result<ConversationArtifacts> {
    validate_harn_run_evidence(facts)?;
    let artifacts = upsert_metadata(
        project_root,
        database,
        record.session_id,
        record.parent_session_id,
        Some(title_from_task(record.task)),
        Some(record.model),
        Some(record.provider),
        None,
        None,
        "burin-headless",
    )?;
    // Harn journals public messages in place during the turn. Appending the
    // reduced replies here duplicates them after all tool activity.
    append_turn_facts(database, record.session_id, facts)?;
    super::interactive::append_pipeline_diagnostics(database, record)?;
    // Headless turns are one-shot product runs, so close the canonical session
    // rather than leaving every finished run as `open`. Closing says only that
    // the session is shut; how the run ended was recorded above as an
    // `agent_run_terminal` event, which is what the run-record projection reads.
    close_session(database, record.session_id)?;
    Ok(artifacts)
}

fn validate_harn_run_evidence(facts: &ConversationTurnFacts<'_>) -> Result<()> {
    let mut previous_totals = crate::usage_store::UsageTotals::default();
    let mut previous_calls = 0_u64;
    let mut previous_attempts = 0_u64;
    for checkpoint in facts.usage_checkpoints {
        anyhow::ensure!(
            checkpoint.llm_calls == previous_calls.saturating_add(1),
            "canonical LLM evidence needs one usage checkpoint per completed call"
        );
        anyhow::ensure!(
            checkpoint.llm_call_attempts >= previous_attempts,
            "canonical LLM attempt totals must not decrease"
        );
        anyhow::ensure!(
            checkpoint.totals.input_tokens >= previous_totals.input_tokens
                && checkpoint.totals.output_tokens >= previous_totals.output_tokens
                && checkpoint.totals.cache_read_tokens >= previous_totals.cache_read_tokens
                && checkpoint.totals.cache_write_tokens >= previous_totals.cache_write_tokens
                && checkpoint.totals.cost_usd.is_finite()
                && checkpoint.totals.cost_usd >= previous_totals.cost_usd,
            "canonical LLM usage totals must be finite and monotonic"
        );
        anyhow::ensure!(
            checkpoint
                .provider
                .as_deref()
                .is_some_and(|value| !value.trim().is_empty())
                && checkpoint
                    .model
                    .as_deref()
                    .is_some_and(|value| !value.trim().is_empty()),
            "canonical LLM evidence needs a provider and model"
        );
        previous_totals = checkpoint.totals;
        previous_calls = checkpoint.llm_calls;
        previous_attempts = checkpoint.llm_call_attempts;
    }
    for event in facts.tool_call_events {
        anyhow::ensure!(
            !event.tool_call_id.trim().is_empty()
                && !event.tool_name.trim().is_empty()
                && !event.status.trim().is_empty(),
            "canonical tool evidence needs a call id, tool name, and status"
        );
        anyhow::ensure!(
            matches!(event.event, "tool_call" | "tool_call_update"),
            "unknown canonical tool evidence event '{}'",
            event.event
        );
    }
    Ok(())
}

fn append_turn_facts(
    database: &Path,
    session_id: &str,
    facts: &ConversationTurnFacts<'_>,
) -> Result<()> {
    let store = open_canonical_store(database).context("open canonical Harn session store")?;

    for (sequence, checkpoint) in facts.usage_checkpoints.iter().enumerate() {
        let payload = serde_json::json!({
            "sequence": sequence,
            "elapsed_ms": checkpoint.elapsed_ms,
            "usage": {
                "input_tokens": checkpoint.totals.input_tokens,
                "output_tokens": checkpoint.totals.output_tokens,
                "cache_read_tokens": checkpoint.totals.cache_read_tokens,
                "cache_write_tokens": checkpoint.totals.cache_write_tokens,
                "cost_usd": (!checkpoint.totals.cost_is_floor).then_some(checkpoint.totals.cost_usd),
                "known_cost_usd": checkpoint.totals.cost_usd,
                "llm_calls": checkpoint.llm_calls,
                "llm_call_attempts": checkpoint.llm_call_attempts,
                "tool_calls": checkpoint.tool_calls,
            },
            "route": {
                "provider": checkpoint.provider,
                "model": checkpoint.model,
                "serving_base_url": checkpoint.serving_base_url,
                "inference_boundary_rule": checkpoint.inference_boundary_rule,
                "cache_supported": checkpoint.cache_supported,
            },
        });
        let event = AppendEvent::new(
            SessionEventKind::Custom {
                custom_type: USAGE_CHECKPOINT_EVENT_TYPE.to_string(),
            },
            redact_secrets_in_value(&payload),
        );
        block_on(store.append(session_id, event))
            .context("append canonical progressive usage checkpoint")?;
    }

    let payload = serde_json::json!({
        "stance_transitions": facts.stance_transitions,
        "skill_states": facts.skill_states,
        "incomplete_reason": facts.incomplete_reason,
        "end_reason": facts.end_reason,
        "outcome_kind": facts.outcome_kind,
        "terminal_class": facts.terminal_class,
        "error": facts.error,
        "budget_exhausted": facts.budget_exhausted,
        "terminal_outcome": facts.terminal_outcome,
        "sandbox_policy": facts.sandbox_policy,
    });
    let event = AppendEvent::new(
        SessionEventKind::Custom {
            custom_type: AGENT_TURN_EVENT_TYPE.to_string(),
        },
        redact_secrets_in_value(&payload),
    );
    block_on(store.append(session_id, event)).context("append canonical agent turn facts")?;
    block_on(store.update(
        session_id,
        UpdateSession {
            attributes: BTreeMap::from([(
                "completion_receipt".to_string(),
                redact_secrets_in_value(facts.completion_receipt.unwrap_or(&Value::Null)),
            )]),
            ..UpdateSession::default()
        },
    ))
    .context("persist completion receipt for canonical run-record projection")?;
    append_harn_run_evidence(&store, session_id, facts)?;
    Ok(())
}

fn append_harn_run_evidence(
    store: &dyn SessionStore,
    session_id: &str,
    facts: &ConversationTurnFacts<'_>,
) -> Result<()> {
    // The in-process Harn agent loop writes canonical LLM/tool events before
    // Burin settles the turn. ACP checkpoints are a fallback for pipelines
    // that did not write those events; projecting both copies doubles run
    // record calls, tokens, and spend. Match the semantic evidence already in
    // the store and append only genuinely missing rows.
    let existing = read_all_session_events(store, session_id)?;
    let mut matched = vec![false; existing.len()];
    let mut previous_totals = crate::usage_store::UsageTotals::default();
    let mut previous_provider_calls = 0_u64;
    let mut previous_calls = 0_u64;
    let mut previous_attempts = 0_u64;
    for checkpoint in facts.usage_checkpoints {
        let call_delta = checkpoint.llm_calls.saturating_sub(previous_calls);
        anyhow::ensure!(
            call_delta == 1,
            "canonical LLM evidence needs one usage checkpoint per completed call"
        );
        let ledger_gap = checkpoint
            .provider_calls
            .saturating_sub(previous_provider_calls);
        previous_provider_calls = checkpoint.provider_calls;
        if ledger_gap > 1 {
            // The ledger counted calls made before the loop opened. Harn
            // journals every physical call itself, so one merged row here
            // would double count them.
            previous_totals = checkpoint.totals;
            previous_calls = checkpoint.llm_calls;
            previous_attempts = checkpoint.llm_call_attempts;
            continue;
        }
        let delta = checkpoint.totals.delta_since(previous_totals);
        let attempt_delta = checkpoint
            .llm_call_attempts
            .saturating_sub(previous_attempts)
            .max(1);
        if let Some(index) = existing.iter().enumerate().find_map(|(index, event)| {
            (!matched[index] && llm_evidence_matches(event, checkpoint, delta, attempt_delta))
                .then_some(index)
        }) {
            matched[index] = true;
            previous_totals = checkpoint.totals;
            previous_calls = checkpoint.llm_calls;
            previous_attempts = checkpoint.llm_call_attempts;
            continue;
        }
        let payload = serde_json::json!({
            "transcript_event": {
                "kind": "llm_call",
                "role": "assistant",
                "visibility": "internal",
                "text": "",
                "metadata": {
                    "input_tokens": delta.input_tokens,
                    "output_tokens": delta.output_tokens,
                    "cache_read_tokens": delta.cache_read_tokens,
                    "cache_write_tokens": delta.cache_write_tokens,
                    "cost_usd": (!checkpoint.totals.cost_is_floor).then_some(delta.cost_usd),
                    "known_cost_usd": delta.cost_usd,
                    "provider": checkpoint.provider,
                    "model": checkpoint.model,
                    "provider_attempts": {"total": attempt_delta},
                },
            },
        });
        let event = AppendEvent::new(
            SessionEventKind::Custom {
                custom_type: "llm_call".to_string(),
            },
            redact_secrets_in_value(&payload),
        );
        block_on(store.append(session_id, event)).context("append canonical LLM call evidence")?;
        previous_totals = checkpoint.totals;
        previous_calls = checkpoint.llm_calls;
        previous_attempts = checkpoint.llm_call_attempts;
    }

    for raw_event in facts.tool_call_events {
        if let Some(index) = existing.iter().enumerate().find_map(|(index, event)| {
            (!matched[index] && tool_evidence_matches(event, raw_event)).then_some(index)
        }) {
            matched[index] = true;
            continue;
        }
        append_harn_tool_evidence(store, session_id, raw_event)?;
    }
    append_run_terminal(store, session_id, &existing, facts)?;
    Ok(())
}

/// Record how the run ended, as the `agent_run_terminal` event Harn's
/// run-record projection reads.
///
/// Burin used to say nothing here and let the projection infer a finish from
/// the closed session. harn#8167 removed that inference: a closed session that
/// carries no terminal and no final status now projects `status: unknown`,
/// because `closed` says only that somebody shut the session. It is the right
/// call, and the fix is for the writer that knows how the turn ended to say so
/// rather than for the reader to guess.
///
/// Harn's typed terminal is the finer answer and it wins in the projection, so
/// it is carried through verbatim when the loop sealed one. `final_status` is
/// the fallback for a turn that settled without one. A caller that knows
/// neither writes nothing, and `unknown` remains the honest reading.
fn append_run_terminal(
    store: &dyn SessionStore,
    session_id: &str,
    existing: &[StoredEvent],
    facts: &ConversationTurnFacts<'_>,
) -> Result<()> {
    // The in-process Harn loop seals its own terminal. Appending a second one
    // would leave two answers to a question with one owner.
    if existing
        .iter()
        .any(|event| event.kind.discriminator() == "agent_run_terminal")
    {
        return Ok(());
    }
    let terminal = facts.terminal_outcome.and_then(Value::as_object);
    if terminal.is_none() && facts.run_final_status.is_none() {
        return Ok(());
    }
    let terminal_field = |key: &str| {
        terminal
            .and_then(|value| value.get(key))
            .and_then(Value::as_str)
    };
    let payload = serde_json::json!({
        "transcript_event": {
            "kind": "agent_run_terminal",
            "role": "system",
            "visibility": "internal",
            "text": "",
            "metadata": {
                "final_status": facts.run_final_status,
                "stop_reason": facts.incomplete_reason,
                "end_reason": facts.end_reason,
                "terminal_class": facts.terminal_class,
                "error": facts.error,
                "terminal": {
                    "kind": terminal_field("kind"),
                    "owner": terminal_field("owner"),
                    "reason": terminal_field("reason"),
                },
            },
        },
    });
    let event = AppendEvent::new(
        SessionEventKind::Custom {
            custom_type: "agent_run_terminal".to_string(),
        },
        redact_secrets_in_value(&payload),
    );
    block_on(store.append(session_id, event)).context("append canonical run terminal evidence")?;
    Ok(())
}

fn read_all_session_events(store: &dyn SessionStore, session_id: &str) -> Result<Vec<StoredEvent>> {
    block_on(async {
        let mut events = Vec::new();
        let mut from_event_id = None;
        loop {
            let page = store
                .read(
                    session_id,
                    ReadRange {
                        from_event_id,
                        to_event_id: None,
                        limit: None,
                    },
                )
                .await
                .context("read canonical agent evidence")?;
            events.extend(page.events);
            let Some(next) = page.next_cursor else {
                break;
            };
            anyhow::ensure!(
                Some(next) != from_event_id,
                "session evidence cursor did not advance"
            );
            from_event_id = Some(next);
        }
        Ok(events)
    })
}

fn transcript_event_metadata(
    event: &StoredEvent,
) -> Option<(&str, &serde_json::Map<String, Value>)> {
    let transcript_event = event.payload.get("transcript_event")?.as_object()?;
    Some((
        transcript_event.get("kind")?.as_str()?,
        transcript_event.get("metadata")?.as_object()?,
    ))
}

fn llm_evidence_matches(
    event: &StoredEvent,
    checkpoint: &UsageCheckpoint,
    delta: crate::usage_store::UsageDelta,
    attempt_delta: u64,
) -> bool {
    let Some((kind, metadata)) = transcript_event_metadata(event) else {
        return false;
    };
    kind == "llm_call"
        && metadata.get("input_tokens").and_then(Value::as_u64) == Some(delta.input_tokens)
        && metadata.get("output_tokens").and_then(Value::as_u64) == Some(delta.output_tokens)
        && metadata.get("cache_read_tokens").and_then(Value::as_u64)
            == Some(delta.cache_read_tokens)
        && metadata.get("cache_write_tokens").and_then(Value::as_u64)
            == Some(delta.cache_write_tokens)
        && metadata.get("provider").and_then(Value::as_str) == checkpoint.provider.as_deref()
        && metadata.get("model").and_then(Value::as_str) == checkpoint.model.as_deref()
        && metadata
            // Harn's own events carry `cost_usd`; an unpriced row of ours carries only the floor.
            .get("cost_usd")
            .and_then(Value::as_f64)
            .or_else(|| metadata.get("known_cost_usd").and_then(Value::as_f64))
            .is_some_and(|cost| (cost - delta.cost_usd).abs() <= f64::EPSILON)
        && metadata
            .get("provider_attempts")
            .and_then(|attempts| attempts.get("total"))
            .and_then(Value::as_u64)
            .is_none_or(|attempts| attempts == attempt_delta)
}

fn tool_evidence_matches(event: &StoredEvent, expected: &ConversationToolEvent<'_>) -> bool {
    let Some((kind, metadata)) = transcript_event_metadata(event) else {
        return false;
    };
    kind == expected.event
        && metadata.get("tool_call_id").and_then(Value::as_str) == Some(expected.tool_call_id)
        && metadata.get("tool_name").and_then(Value::as_str) == Some(expected.tool_name)
        && metadata.get("status").and_then(Value::as_str) == Some(expected.status)
}

fn append_harn_tool_evidence(
    store: &dyn SessionStore,
    session_id: &str,
    raw_event: &ConversationToolEvent<'_>,
) -> Result<()> {
    anyhow::ensure!(
        !raw_event.tool_call_id.trim().is_empty(),
        "canonical tool evidence is missing tool_call_id"
    );
    anyhow::ensure!(
        !raw_event.tool_name.trim().is_empty(),
        "canonical tool evidence is missing tool_name"
    );
    let kind = raw_event.event;
    let tool_call_id = raw_event.tool_call_id;
    let tool_name = raw_event.tool_name;
    let status = raw_event.status;
    let metadata = serde_json::json!({
        "tool_call_id": tool_call_id,
        "tool_name": tool_name,
        "status": status,
        "raw_input": raw_event.raw_input,
        "is_error": matches!(status, "failed" | "rejected" | "parse_aborted"),
    });
    let event_kind = match kind {
        "tool_call" => SessionEventKind::ToolCall,
        "tool_call_update" => SessionEventKind::Custom {
            custom_type: "tool_call_update".to_string(),
        },
        other => anyhow::bail!("unknown canonical tool evidence event '{other}'"),
    };
    let payload = serde_json::json!({
        "transcript_event": {
            "kind": kind,
            "role": "assistant",
            "visibility": "internal",
            "text": "",
            "metadata": metadata,
        },
    });
    block_on(store.append(
        session_id,
        AppendEvent::new(event_kind, redact_secrets_in_value(&payload)),
    ))
    .context("append canonical tool lifecycle evidence")?;

    if let Some(output) = raw_event.raw_output {
        let text = output
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| output.to_string());
        let result = serde_json::json!({
            "transcript_event": {
                "kind": "tool_result",
                "role": "tool",
                "visibility": "internal",
                "text": redact_secrets_in_text(&text),
                "metadata": {
                    "tool_call_id": tool_call_id,
                    "is_error": matches!(status, "failed" | "rejected" | "parse_aborted"),
                },
            },
        });
        block_on(store.append(
            session_id,
            AppendEvent::new(SessionEventKind::ToolResult, result),
        ))
        .context("append canonical tool result evidence")?;
    }
    Ok(())
}

fn close_session(database: &Path, session_id: &str) -> Result<()> {
    let store = open_canonical_store(database).context("open canonical Harn session store")?;
    match block_on(store.close(session_id)) {
        Ok(_) => Ok(()),
        Err(StoreError::Conflict(_)) => Ok(()), // already closed
        Err(error) => Err(error).context("close canonical Harn session after headless turn"),
    }
}
