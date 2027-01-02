//! Saving a sent message before the app has prepared its turn.

use std::{collections::BTreeMap, path::Path};

#[derive(Debug, PartialEq, uniffi::Error)]
pub enum SaveMessageError {
    /// Another writer has the chat, such as a reply that is still ending.
    InUse,
    Failed {
        reason: String,
    },
}

impl std::fmt::Display for SaveMessageError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InUse => f.write_str("the chat is in use"),
            Self::Failed { reason } => f.write_str(reason),
        }
    }
}

impl std::error::Error for SaveMessageError {}

fn failed(error: impl std::fmt::Display) -> SaveMessageError {
    SaveMessageError::Failed {
        reason: error.to_string(),
    }
}

/// Save a message to a chat no turn is running in, and return its place in the
/// chat's history. The turn that is sent with `message_id` continues it.
/// `content` is the JSON list of content blocks that turn would carry, and
/// `is_new` says that `session_id` was just made up for a new chat.
#[uniffi::export]
pub fn save_message_before_turn(
    project_root: String,
    state_root: String,
    session_id: String,
    is_new: bool,
    message_id: String,
    content: String,
) -> Result<String, SaveMessageError> {
    let blocks: Vec<serde_json::Value> = serde_json::from_str(&content).map_err(failed)?;
    let environment = BTreeMap::from([("HARN_STATE_DIR".to_string(), state_root)]);
    let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(environment);
    let scope =
        harn_vm::SessionStoreScope::resolve(Path::new(&project_root), &launcher).map_err(failed)?;
    harn_vm::on_vm_stack(|| {
        let session = if is_new {
            harn_vm::UnopenedSession::New(&session_id)
        } else {
            harn_vm::UnopenedSession::Stored(&session_id)
        };
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(failed)?;
        runtime
            .block_on(harn_vm::save_prompt_unopened(
                &scope,
                session,
                &message_id,
                &blocks,
            ))
            .map(|saved| saved.source_event_id)
            .map_err(|error| match harn_vm::error_to_category(&error) {
                harn_vm::ErrorCategory::ResourceBusy => SaveMessageError::InUse,
                _ => failed(error),
            })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_message_has_one_place_and_a_missing_chat_is_not_made() {
        let project = tempfile::tempdir().unwrap();
        let state = project.path().join("state");
        let save = |chat: &str, is_new| {
            save_message_before_turn(
                project.path().to_string_lossy().into_owned(),
                state.to_string_lossy().into_owned(),
                chat.into(),
                is_new,
                "message".into(),
                r#"[{"type": "text", "text": "hello"}]"#.into(),
            )
        };
        let first = save("chat", true).unwrap();
        assert_eq!(save("chat", false), Ok(first));
        assert!(matches!(
            save("gone", false),
            Err(SaveMessageError::Failed { .. })
        ));
    }
}
