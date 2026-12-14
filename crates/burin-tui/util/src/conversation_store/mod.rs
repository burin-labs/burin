//! Thin Burin metadata projection over Harn's canonical transcript store.
//!
//! The agent loop already persists ordered message/tool/terminal mutations.
//! These helpers retain their product-facing call shape while updating only
//! session metadata and usage. They never write a parallel JSON snapshot or
//! cumulative NDJSON chronology.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use crate::private_state;
use crate::session_catalog::{canonical_session_store_path, open_canonical_store};
use crate::usage_store::UsageCheckpoint;
use anyhow::{Context, Result};
use futures::executor::block_on;
use harn_session_store::{
    AppendEvent, CreateSession, EventId, SessionEventKind, SessionStore, SessionType, StoreError,
};
use serde_json::Value;

pub const USAGE_CHECKPOINT_EVENT_TYPE: &str = "burin.usage_checkpoint.v1";
pub const AGENT_TURN_EVENT_TYPE: &str = "burin.agent_turn.v1";

mod headless;
mod interactive;
mod metadata;
#[cfg(test)]
mod tests;

pub use headless::persist_headless_conversation;
pub use interactive::{
    close_unused_interactive_session, close_unused_interactive_session_at_store,
    persist_interactive_session_open, persist_interactive_turn,
};
pub use metadata::{read_session_title, session_is_unnamed, write_derived_title};

/// Create `.harn/` (if needed) and force owner-only modes on the directory and
/// the SQLite file. The store carries the same sensitive class as the retired
/// `.burin/conversations/` pair (#5747).
pub(super) fn ensure_private_canonical_store(database: &Path) -> Result<()> {
    if let Some(parent) = database.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("create Harn state directory {}", parent.display()))?;
        private_state::restrict_dir_to_owner(parent);
    }
    if database.is_file() {
        private_state::restrict_file_to_owner(database);
    }
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConversationMetadata<'a> {
    pub session_id: &'a str,
    pub parent_session_id: Option<&'a str>,
    pub task: &'a str,
    pub provider: &'a str,
    pub model: &'a str,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub pipeline_logs: &'a [ConversationPipelineLog<'a>],
    pub pipeline_logs_dropped: u64,
}

/// A borrowed projection of the shared turn reducer's already-bounded
/// diagnostic event. Keeping this type in the persistence layer avoids a
/// dependency cycle from `burin-tui-util` back to `session-core`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConversationPipelineLog<'a> {
    pub level: &'a str,
    pub message: &'a str,
    pub fields: Option<&'a Value>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ConversationToolEvent<'a> {
    pub tool_call_id: &'a str,
    pub tool_name: &'a str,
    pub status: &'a str,
    pub event: &'a str,
    pub raw_input: Option<&'a Value>,
    pub raw_output: Option<&'a Value>,
}

/// Agent facts already reduced by the headless runtime and projected into the
/// canonical session chronology. The owning runtime types live in
/// `session-core`, which intentionally cannot be a dependency of this utility
/// crate; JSON values preserve those Harn-owned shapes without re-deriving
/// them here.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ConversationTurnFacts<'a> {
    pub stance_transitions: &'a [Value],
    pub skill_states: &'a [Value],
    pub incomplete_reason: Option<&'a str>,
    /// Completion's projected end state, independently of the producer's stop cause.
    pub end_reason: Option<&'a str>,
    pub outcome_kind: Option<&'a str>,
    pub terminal_class: Option<&'a str>,
    pub error: Option<&'a str>,
    pub budget_exhausted: Option<&'a Value>,
    pub terminal_outcome: Option<&'a Value>,
    /// The lifecycle status the runtime observed for this turn, in Harn's
    /// `AgentLifecycleState` wire vocabulary (`completed`, `failed`, ...).
    ///
    /// This is the run's own verdict, and the store records it as an
    /// `agent_run_terminal` event so Harn's run-record projection has evidence
    /// to read. Closing a session is NOT that evidence: since harn#8167 a
    /// closed session with no terminal projects `status: unknown`, which is the
    /// honest answer when nothing said how the run ended.
    ///
    /// `None` therefore means "no writer observed a terminal", not "it went
    /// fine". A caller that knows how its turn ended must say so here.
    pub run_final_status: Option<&'a str>,
    /// The completion owner's receipt, preserved for Harn's run-record projection.
    /// `None` is persisted as explicit JSON null, not an omitted observation.
    pub completion_receipt: Option<&'a Value>,
    /// The sandbox policy this turn executed under, as `burin.sandbox_policy.v1`.
    /// The durable record carries it so a later reader can tell what confined
    /// the run, rather than inferring it from the profile the operator asked
    /// for.
    pub sandbox_policy: Option<&'a Value>,
    pub usage_checkpoints: &'a [UsageCheckpoint],
    /// Ordered, normalized tool lifecycle events from the ACP reducer.
    pub tool_call_events: &'a [ConversationToolEvent<'a>],
}

/// One canonical database path shared by every product projection.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConversationArtifacts {
    pub store_path: PathBuf,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InteractiveConversationSeed<'a> {
    pub session_id: &'a str,
    pub parent_session_id: Option<&'a str>,
    pub title: Option<&'a str>,
    pub provider: &'a str,
    pub model: &'a str,
    pub source: &'a str,
}

pub fn conversation_persistence_selftest(project_root: &str) -> Result<(), String> {
    feedback_sidecar_write_readback_selftest(project_root).map_err(|error| error.to_string())?;

    let database = canonical_session_store_path(project_root);
    ensure_private_canonical_store(&database).map_err(|error| error.to_string())?;
    let store = open_canonical_store(&database)
        .map_err(|error| format!("open canonical Harn session store: {error}"))?;
    ensure_private_canonical_store(&database).map_err(|error| error.to_string())?;

    let mut attributes = BTreeMap::new();
    attributes.insert(
        "source".to_string(),
        Value::String("burin-persistence-selftest".to_string()),
    );
    let probe = block_on(store.create(CreateSession {
        project_scope: Some(crate::session_catalog::workspace_scope(project_root)),
        cwd: Some(project_root.to_string()),
        session_type: Some(SessionType::User),
        attributes,
        ..CreateSession::default()
    }))
    .context("write canonical persistence probe")
    .map_err(|error| error.to_string())?;

    let readback = block_on(store.describe(&probe.id))
        .context("read back canonical persistence probe")
        .and_then(|stored| {
            if stored.attributes.get("source")
                == Some(&Value::String("burin-persistence-selftest".to_string()))
            {
                Ok(())
            } else {
                anyhow::bail!("canonical persistence probe readback did not match its write")
            }
        });
    let cleanup = block_on(store.hard_delete(&probe.id))
        .context("remove canonical persistence probe after readback");
    readback.map_err(|error| error.to_string())?;
    cleanup.map_err(|error| error.to_string())?;
    Ok(())
}

/// Exercise the derived feedback JSONL directory separately from the canonical
/// session database. Feedback writes use this path directly, so a healthy
/// SQLite store cannot prove that feedback snapshots will persist.
fn feedback_sidecar_write_readback_selftest(project_root: &str) -> Result<()> {
    let directory = crate::session_catalog::conversations_dir(project_root);
    std::fs::create_dir_all(&directory).with_context(|| {
        format!(
            "create feedback persistence directory {}",
            directory.display()
        )
    })?;
    private_state::restrict_dir_to_owner(&directory);

    let probe_name = format!(
        ".persistence-probe-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    );
    let path = directory.join(probe_name);
    let expected = b"burin-persistence-selftest\n";
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)
        .with_context(|| format!("create feedback persistence probe {}", path.display()))?;
    private_state::restrict_file_to_owner(&path);
    use std::io::Write as _;
    let probe = (|| -> Result<Vec<u8>> {
        file.write_all(expected)
            .with_context(|| format!("write feedback persistence probe {}", path.display()))?;
        file.sync_all()
            .with_context(|| format!("sync feedback persistence probe {}", path.display()))?;
        drop(file);
        std::fs::read(&path)
            .with_context(|| format!("read back feedback persistence probe {}", path.display()))
    })();
    let cleanup = std::fs::remove_file(&path)
        .with_context(|| format!("remove feedback persistence probe {}", path.display()));
    let readback = probe?;
    cleanup?;
    anyhow::ensure!(
        readback == expected,
        "feedback persistence probe readback did not match its write"
    );
    Ok(())
}

pub fn read_parent_session_id(project_root: &str, session_id: &str) -> Option<String> {
    let database = canonical_session_store_path(project_root);
    if !database.is_file() {
        return None;
    }
    let store = open_canonical_store(database).ok()?;
    block_on(store.describe(session_id)).ok()?.parent_session_id
}

/// Append one Burin feedback annotation to Harn's canonical session history.
/// Sidecar JSONL files are derived analysis tails; this event is the durable
/// identity that every product surface can project and link.
pub fn append_feedback_annotation(
    project_root: &str,
    session_id: &str,
    feedback: Value,
) -> Result<EventId> {
    let database = canonical_session_store_path(project_root);
    ensure_private_canonical_store(&database)?;
    let store = open_canonical_store(&database).context("open canonical Harn session store")?;
    ensure_private_canonical_store(&database)?;
    match block_on(store.describe(session_id)) {
        Ok(_) => {}
        Err(StoreError::NotFound(_)) => {
            let mut attributes = BTreeMap::new();
            attributes.insert(
                "source".to_string(),
                Value::String("burin-feedback-import".to_string()),
            );
            block_on(store.create(CreateSession {
                id: Some(session_id.to_string()),
                project_scope: Some(crate::session_catalog::workspace_scope(project_root)),
                cwd: Some(project_root.to_string()),
                session_type: Some(SessionType::User),
                attributes,
                ..CreateSession::default()
            }))
            .context("create canonical session for feedback annotation")?;
        }
        Err(error) => return Err(error).context("describe canonical feedback session"),
    }
    let visible_text = feedback
        .get("text")
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
        .or_else(|| feedback.get("kind").and_then(Value::as_str))
        .unwrap_or("feedback");
    let role = feedback
        .get("source")
        .and_then(Value::as_str)
        .unwrap_or("user");
    let payload = serde_json::json!({
        "transcript_event": {
            "text": visible_text,
            "role": "user",
            "metadata": {
                "annotation_kind": "burin.feedback.v1",
                "source": role,
                "node_id": feedback.get("node_id").cloned().unwrap_or(Value::Null),
                "span_id": feedback.get("span_id").cloned().unwrap_or(Value::Null),
            }
        },
        "feedback": feedback,
    });
    let mut event = AppendEvent::new(
        SessionEventKind::Custom {
            custom_type: "burin.feedback.v1".to_string(),
        },
        payload,
    );
    event.actor = Some("user".to_string());
    block_on(store.append(session_id, event))
        .map(|stored| stored.event_id)
        .context("append canonical feedback annotation")
}
