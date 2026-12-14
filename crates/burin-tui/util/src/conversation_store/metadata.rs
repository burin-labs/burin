//! Session metadata upsert and derived-title reads/writes.

use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result};
use futures::executor::block_on;
use harn_session_store::{CreateSession, SessionStore, SessionType, StoreError, UpdateSession};
use serde_json::Value;

use super::{ensure_private_canonical_store, ConversationArtifacts};
use crate::secret_redaction::redact_secrets_in_text;
use crate::session_catalog::{canonical_session_store_path, open_canonical_store};

/// Whether the stored session still carries a placeholder name.
///
/// A store read failure answers `true`: naming a session that turns out to be
/// named already is a derived write the pin rule can reject, while skipping the
/// name of a session that had none leaves it permanently unnamed.
pub fn session_is_unnamed(project_root: &str, session_id: &str) -> bool {
    let database = canonical_session_store_path(project_root);
    let Ok(store) = open_canonical_store(&database) else {
        return true;
    };
    match block_on(store.describe(session_id)) {
        Ok(meta) => meta
            .title
            .as_deref()
            .is_none_or(crate::session_title::is_unnamed),
        Err(_) => true,
    }
}

/// The session's name as a person would read it, or `None` when it still
/// carries a placeholder.
///
/// Returning `None` rather than the placeholder is deliberate: a consumer that
/// falls back to the project name produces better copy than one that renders
/// "New conversation" as if it meant something.
pub fn read_session_title(project_root: &str, session_id: &str) -> Option<String> {
    let database = canonical_session_store_path(project_root);
    let store = open_canonical_store(&database).ok()?;
    let meta = block_on(store.describe(session_id)).ok()?;
    let title = meta.title?;
    let trimmed = title.trim();
    if crate::session_title::is_unnamed(trimmed) {
        return None;
    }
    Some(trimmed.to_string())
}

/// Store a generated session name.
///
/// The write names NO pin intent, which is what makes it derived: the Harn
/// session store keeps a name the user pinned instead of taking this one. That
/// rule has one owner (`resolve_title_update`); do not re-check it here.
pub fn write_derived_title(project_root: &str, session_id: &str, title: &str) -> Result<()> {
    let database = canonical_session_store_path(project_root);
    let store = open_canonical_store(&database).context("open canonical Harn session store")?;
    block_on(store.update(
        session_id,
        UpdateSession {
            title: Some(title.to_string()),
            title_pinned: None,
            ..UpdateSession::default()
        },
    ))
    .with_context(|| format!("store generated name for session {session_id}"))?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn upsert_metadata(
    project_root: &str,
    database: &Path,
    session_id: &str,
    parent_session_id: Option<&str>,
    title: Option<String>,
    model: Option<&str>,
    provider: Option<&str>,
    usage_input: Option<u64>,
    usage_output: Option<u64>,
    source: &str,
) -> Result<ConversationArtifacts> {
    ensure_private_canonical_store(database)?;
    let store = open_canonical_store(database).context("open canonical Harn session store")?;
    ensure_private_canonical_store(database)?;
    let title = title.filter(|value| !value.trim().is_empty());
    let model = model
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string);
    let parent_session_id = parent_session_id
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string);

    // The provider is a fact about the run, not about who created the session
    // row, so both arms below must write it. Keeping it in the create arm alone
    // held only while this caller always won the create. Once the agent loop
    // journals into the session the host already opened (bc#8120), Harn creates
    // that row first, this upsert takes the update arm, and the provider was
    // silently dropped: `sessions list` reported `last_provider` as null for
    // every headless run.
    let provider_attribute = provider
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|provider| {
            BTreeMap::from([("provider".to_string(), Value::String(provider.to_string()))])
        });

    match block_on(store.describe(session_id)) {
        Ok(_) => {
            block_on(store.update(
                session_id,
                UpdateSession {
                    title,
                    model,
                    parent_session_id,
                    project_scope: Some(crate::session_catalog::workspace_scope(project_root)),
                    usage_input,
                    usage_output,
                    // Attributes MERGE, so this writes the provider without
                    // disturbing keys another producer owns. Producer identity
                    // is deliberately not merged here: the row already names
                    // whoever created it, and this caller did not.
                    attributes: provider_attribute.unwrap_or_default(),
                    ..UpdateSession::default()
                },
            ))
            .context("update canonical Harn session metadata")?;
        }
        Err(StoreError::NotFound(_)) => {
            let mut attributes = producer_attributes(source);
            attributes.extend(provider_attribute.unwrap_or_default());
            block_on(store.create(CreateSession {
                id: Some(session_id.to_string()),
                parent_session_id,
                title,
                cwd: Some(project_root.to_string()),
                model,
                session_type: Some(SessionType::User),
                project_scope: Some(crate::session_catalog::workspace_scope(project_root)),
                usage_input: usage_input.unwrap_or_default(),
                usage_output: usage_output.unwrap_or_default(),
                attributes,
                ..CreateSession::default()
            }))
            .context("create canonical Harn session metadata")?;
        }
        Err(error) => return Err(error).context("describe canonical Harn session"),
    }

    Ok(ConversationArtifacts {
        store_path: database.to_path_buf(),
    })
}

/// Stable build provenance that Harn's session-to-run projector can normalize
/// without knowing anything about Burin. Optional revisions are omitted when
/// a development build cannot prove them; versions are always present.
fn producer_attributes(source: &str) -> BTreeMap<String, Value> {
    let mut attributes = BTreeMap::from([
        ("source".to_string(), Value::String(source.to_string())),
        (
            "source_version".to_string(),
            Value::String(crate::product_info::version().to_string()),
        ),
        (
            "harn_version".to_string(),
            Value::String(crate::product_info::linked_harn().version.to_string()),
        ),
    ]);
    for (key, value) in [
        ("source_revision", crate::product_info::git_sha()),
        ("harn_revision", crate::product_info::linked_harn().revision),
    ] {
        if !value.is_empty() && value != "unknown" {
            attributes.insert(key.to_string(), Value::String(value.to_string()));
        }
    }
    attributes
}

/// Session titles are stored as session metadata rather than as events, so the
/// store's event-redaction hook never sees them. Redact here instead: a task
/// line is free text and routinely carries an inline credential.
pub(super) fn title_from_task(task: &str) -> String {
    let redacted = redact_secrets_in_text(task);
    let normalized = redacted.split_whitespace().collect::<Vec<_>>().join(" ");
    if normalized.is_empty() {
        return crate::session_title::UNNAMED_SESSION.to_string();
    }
    normalized.chars().take(80).collect()
}
