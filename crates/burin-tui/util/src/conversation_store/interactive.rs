//! Interactive TUI session seed, first-turn metadata, and unused-seed discard.

use anyhow::{Context, Result};
use futures::executor::block_on;
use harn_session_store::{AppendEvent, SessionEventKind, SessionStore, StoreError};

use super::metadata::{title_from_task, upsert_metadata};
use super::{ConversationArtifacts, ConversationMetadata, InteractiveConversationSeed};
use crate::secret_redaction::{redact_secrets_in_text, redact_secrets_in_value};
use crate::session_catalog::{canonical_session_store_path, open_canonical_store};

/// Discard a launch seed that never grew a turn (bc#6310).
///
/// Closing would write a close event and leave a one-event leftover in the
/// picker. Hard-delete is the honest quit for an unused seed.
pub fn close_unused_interactive_session(project_root: &str, session_id: &str) -> Result<()> {
    let database = canonical_session_store_path(project_root);
    if !database.is_file() {
        return Ok(());
    }
    discard_unused_session_at_store(&database, session_id).map(|_| ())
}

/// Discard an unused seed only in the captured store and selected workspace.
/// Returns true when absent or discarded, false when recorded events retain it.
pub fn close_unused_interactive_session_at_store(
    database: &std::path::Path,
    project_root: &std::path::Path,
    session_id: &str,
) -> Result<bool> {
    if crate::session_catalog::describe_project_session_at_store(
        database,
        project_root,
        session_id,
    )?
    .is_none()
    {
        return Ok(true);
    }
    discard_unused_session_at_store(database, session_id)
}

fn discard_unused_session_at_store(database: &std::path::Path, session_id: &str) -> Result<bool> {
    let store = open_canonical_store(database).context("open canonical Harn session store")?;
    let meta = match block_on(store.describe(session_id)) {
        Ok(meta) => meta,
        Err(StoreError::NotFound(_)) => return Ok(true),
        Err(error) => {
            return Err(error).context("describe session before discarding an unused launch seed")
        }
    };
    if meta.event_count > 0 {
        return Ok(false);
    }
    match block_on(store.hard_delete(session_id)) {
        Ok(()) => Ok(true),
        Err(StoreError::NotFound(_)) => Ok(true),
        Err(error) => Err(error).context("discard unused interactive launch seed"),
    }
}

pub fn persist_interactive_turn(
    project_root: &str,
    record: &ConversationMetadata<'_>,
    source: &str,
) -> Result<ConversationArtifacts> {
    // Only name a session that has no name yet. This used to re-derive a title
    // from the latest task on EVERY settled turn, so an unpinned name moved
    // under the user as the conversation went on. The store's pin rule stopped
    // a typed name from being clobbered but said nothing about churn between
    // two generated ones (bc#6905).
    let title = super::session_is_unnamed(project_root, record.session_id)
        .then(|| title_from_task(record.task));
    let artifacts = upsert_metadata(
        project_root,
        &canonical_session_store_path(project_root),
        record.session_id,
        record.parent_session_id,
        title,
        Some(record.model),
        Some(record.provider),
        Some(record.input_tokens),
        Some(record.output_tokens),
        source,
    )?;
    append_pipeline_diagnostics(&artifacts.store_path, record)?;
    Ok(artifacts)
}

pub(super) fn append_pipeline_diagnostics(
    database: &std::path::Path,
    record: &ConversationMetadata<'_>,
) -> Result<()> {
    if record.pipeline_logs.is_empty() && record.pipeline_logs_dropped == 0 {
        return Ok(());
    }
    let store = open_canonical_store(database).context("open canonical Harn session store")?;
    let logs = record
        .pipeline_logs
        .iter()
        .map(|event| {
            serde_json::json!({
                "level": event.level,
                "message": redact_secrets_in_text(event.message),
                "fields": event.fields.map(redact_secrets_in_value),
            })
        })
        .collect::<Vec<_>>();
    let event = AppendEvent::new(
        SessionEventKind::Custom {
            custom_type: "burin.pipeline_diagnostics.v1".to_string(),
        },
        serde_json::json!({
            "pipeline_logs": logs,
            "pipeline_logs_dropped": record.pipeline_logs_dropped,
        }),
    );
    block_on(store.append(record.session_id, event))
        .context("append canonical pipeline diagnostics")?;
    Ok(())
}

pub fn persist_interactive_session_open(
    project_root: &str,
    seed: &InteractiveConversationSeed<'_>,
) -> Result<ConversationArtifacts> {
    upsert_metadata(
        project_root,
        &canonical_session_store_path(project_root),
        seed.session_id,
        seed.parent_session_id,
        Some(
            seed.title
                .unwrap_or(crate::session_title::UNNAMED_SESSION)
                .to_string(),
        ),
        Some(seed.model),
        Some(seed.provider),
        None,
        None,
        seed.source,
    )
}
