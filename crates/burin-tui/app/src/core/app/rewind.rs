//! Esc-Esc rewind: pick an earlier message, then what to rewind. The
//! conversation forks just before the message (the old branch stays in
//! `/sessions`); files this conversation changed since then are restored
//! through Harn's workspace checkpoint, which refuses files edited elsewhere.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use burin_tui_engine::AcpClientTransport;
use burin_tui_protocol::HarnCanonicalHistoryPosition;
use burin_tui_state::{MessageRole, Overlay};
use burin_tui_util::localization::translate;
use burin_tui_widgets::PickerItem;
use serde_json::{json, Value};

use super::{App, PendingCommandResponse};

/// How soon a second Esc must follow the first to open the picker.
pub const REWIND_CHORD_WINDOW: Duration = Duration::from_millis(1000);

const REWIND_NOTICE: &str = "Rewound to before that message; it is back in the composer. The earlier branch stays in the header's ‹ › switcher (alt+← and alt+→ on an empty composer).";
const REWIND_STATUS: &str = "Rewound; what happened to files is in the transcript.";
const FILES_UNCHANGED: &str = "Files were not changed.";
pub(crate) const RESTORE_UNCONFIRMED: &str = "Burin couldn't confirm whether files were restored: the connection to the agent ended before it answered. Some files may have changed, so check them before you continue.";
pub(crate) const REWIND_IN_FLIGHT: &str = "A rewind is still finishing; wait for its result first.";
const NO_FILE_CHECKPOINT: &str =
    "Files were not changed: Burin has no file checkpoint for this message.";

/// What a rewind puts back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RewindScope {
    ConversationAndCode,
    ConversationOnly,
    CodeOnly,
}

impl RewindScope {
    const ALL: [Self; 3] = [
        Self::ConversationAndCode,
        Self::ConversationOnly,
        Self::CodeOnly,
    ];

    fn id(self) -> &'static str {
        match self {
            Self::ConversationAndCode => "conversation-and-code",
            Self::ConversationOnly => "conversation",
            Self::CodeOnly => "code",
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::ConversationAndCode => "Conversation and code",
            Self::ConversationOnly => "Conversation only (files stay as they are)",
            Self::CodeOnly => "Code only (stay in this conversation)",
        }
    }

    fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|scope| scope.id() == id)
    }
}

/// How Harn's history names a prompt: the history id a live echo carries, or
/// the durable row a restored recap names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RewindAnchor {
    HistoryId(String),
    StoreEvent(u64),
}

impl RewindAnchor {
    pub(super) fn names(&self, position: &HarnCanonicalHistoryPosition) -> bool {
        match self {
            Self::HistoryId(id) => position.source_event_id == *id,
            Self::StoreEvent(event_id) => position.boundary.event_id == Some(*event_id),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RewindTarget {
    pub anchor: RewindAnchor,
    pub prompt: String,
    /// The identity to ask Harn about, not proof that a boundary was captured.
    pub checkpoint_boundary_id: Option<String>,
}

#[derive(Debug, Default)]
pub struct RewindState {
    /// Caller identity sent with a prompt -> its timeline message id.
    pub(super) prompt_identities: HashMap<String, String>,
    /// Timeline message id -> where Harn's history holds that prompt.
    anchors: HashMap<String, RewindAnchor>,
    /// Timeline message id -> caller identity sent with the original prompt.
    checkpoint_boundaries: HashMap<String, String>,
    /// Delivery request id -> the rewind identity its turn will carry.
    delivery_identities: HashMap<u64, String>,
    last_escape_at: Option<Instant>,
    /// The fork and prompt to restore once its history has loaded.
    announce_after_load: Option<(String, String)>,
    /// The message chosen in the first picker, awaiting a scope choice.
    scope_for: Option<String>,
    /// What happened to files, shown with the fork's notice.
    files_outcome: Option<String>,
    /// The active conversation's sibling branches, when it has any.
    pub(super) branches: Option<super::rewind_branches::Branches>,
    /// Files to restore once the rewind fork has loaded.
    pending_files: Option<PendingFileRestore>,
    /// A loaded fork's restore, sent on the next runtime pass: session, boundary.
    queued_restore: Option<(String, String)>,
    /// A sent restore lost its reply. Shown once the session that replaced the
    /// connection has settled, because adopting it clears the transcript.
    unconfirmed_restore: bool,
}

#[derive(Debug)]
struct PendingFileRestore {
    parent_session_id: String,
    boundary_id: String,
    /// The fork holds a copy of the parent's file history, so restoring on
    /// the fork leaves the original branch's history whole.
    inherited: bool,
}

impl App {
    /// The caller identity Harn echoes back with this prompt's history id.
    pub(crate) fn prompt_identity(&mut self, timeline_message_id: &str) -> String {
        let identity = format!("tui-{}-{timeline_message_id}", std::process::id());
        self.rewind
            .prompt_identities
            .insert(identity.clone(), timeline_message_id.to_string());
        identity
    }

    /// The identity a message on screen was sent or stored under.
    pub(crate) fn sent_prompt_identity(&self, timeline_message_id: &str) -> Option<&str> {
        let stored = self.rewind.checkpoint_boundaries.get(timeline_message_id);
        stored.map(String::as_str).or_else(|| {
            self.rewind
                .prompt_identities
                .iter()
                .find(|(_, message_id)| *message_id == timeline_message_id)
                .map(|(identity, _)| identity.as_str())
        })
    }

    /// A message sent again keeps its identity, so Harn's echo finds its row.
    pub(crate) fn rebind_prompt_identity(&mut self, identity: &str, timeline_message_id: &str) {
        self.rewind
            .prompt_identities
            .insert(identity.to_string(), timeline_message_id.to_string());
    }

    pub(crate) fn bind_user_message_anchor(&mut self, identity: Option<&str>, history_id: String) {
        let Some(identity) = identity else {
            return;
        };
        let Some(message_id) = self.rewind.prompt_identities.remove(identity) else {
            return;
        };
        self.rewind
            .checkpoint_boundaries
            .insert(message_id.clone(), identity.to_string());
        self.rewind
            .anchors
            .insert(message_id, RewindAnchor::HistoryId(history_id));
    }

    pub(crate) fn bind_restored_prompt(
        &mut self,
        message_id: String,
        anchor: RewindAnchor,
        checkpoint_id: Option<String>,
    ) {
        if let Some(checkpoint_id) = checkpoint_id {
            self.rewind
                .checkpoint_boundaries
                .insert(message_id.clone(), checkpoint_id);
        } else {
            self.rewind.checkpoint_boundaries.remove(&message_id);
        }
        self.rewind.anchors.insert(message_id, anchor);
    }

    /// Prompts on screen that Harn can fork before, newest first, keyed by
    /// timeline message id.
    fn rewind_targets(&self) -> Vec<(String, RewindTarget)> {
        let mut targets: Vec<(String, RewindTarget)> = self
            .timeline
            .messages()
            .filter(|m| m.role == MessageRole::User)
            .filter_map(|m| {
                self.rewind.anchors.get(&m.id).map(|anchor| {
                    let target = RewindTarget {
                        anchor: anchor.clone(),
                        prompt: m.text.clone(),
                        checkpoint_boundary_id: self
                            .rewind
                            .checkpoint_boundaries
                            .get(&m.id)
                            .cloned(),
                    };
                    (m.id.clone(), target)
                })
            })
            .collect();
        targets.reverse();
        targets
    }

    pub(super) fn rewind_picker_items(&self) -> Vec<PickerItem> {
        self.rewind_targets()
            .into_iter()
            .map(|(message_id, target)| {
                let label = target
                    .prompt
                    .lines()
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_string();
                PickerItem::new(message_id, label)
            })
            .collect()
    }

    /// Record an Esc press. True when it is the second one inside the window.
    pub(crate) fn note_escape(&mut self, now: Instant) -> bool {
        let second = self
            .rewind
            .last_escape_at
            .is_some_and(|previous| now.duration_since(previous) <= REWIND_CHORD_WINDOW);
        self.rewind.last_escape_at = if second { None } else { Some(now) };
        second
    }

    /// Any input other than Esc breaks the chord, so a stale first press
    /// cannot pair with a later one.
    pub(crate) fn reset_escape_chord(&mut self) {
        self.rewind.last_escape_at = None;
    }

    /// Remember the identity a queued delivery's turn must carry.
    pub(crate) fn bind_delivery_identity(
        &mut self,
        request_id: u64,
        echo_id: &str,
        identity: &str,
    ) {
        self.rewind
            .prompt_identities
            .insert(identity.to_string(), echo_id.to_string());
        self.rewind
            .delivery_identities
            .insert(request_id, identity.to_string());
    }

    pub(crate) fn take_delivery_identity(&mut self, request_id: u64) -> Option<String> {
        self.rewind.delivery_identities.remove(&request_id)
    }

    pub(crate) fn rebind_delivery_identity(
        &mut self,
        old_request_id: u64,
        new_request_id: u64,
        text: &str,
    ) {
        if let Some(identity) = self.rewind.delivery_identities.remove(&old_request_id) {
            if let Some(echo_id) = self.rewind.prompt_identities.get(&identity) {
                self.timeline.replace_user_message(echo_id, text);
            }
            self.rewind
                .delivery_identities
                .insert(new_request_id, identity);
        }
    }

    pub(crate) fn open_rewind_picker(&mut self) {
        if self.turn_in_flight() {
            return;
        }
        if self.refuse_while_rewinding() {
            return;
        }
        if self.rewind_targets().is_empty() {
            self.set_ui_notice(Some(
                "Nothing to rewind yet: no earlier message in this conversation can be forked."
                    .to_string(),
            ));
            return;
        }
        self.open_overlay(Overlay::RewindPicker);
    }

    fn rewind_target(&self, message_id: &str) -> Result<RewindTarget, String> {
        let (_, target) = self
            .rewind_targets()
            .into_iter()
            .find(|(id, _)| id == message_id)
            .ok_or("That message is no longer in this conversation.")?;
        if self.turn_in_flight() {
            return Err(burin_tui_util::localization::translate(
                "Stop the running turn before rewinding.",
            )
            .to_string());
        }
        Ok(target)
    }

    /// The first picker's choice. Returns true when the scope picker opened;
    /// a message with no file checkpoint rewinds the conversation directly.
    pub(crate) fn rewind_to(
        &mut self,
        transport: &dyn AcpClientTransport,
        message_id: &str,
    ) -> Result<bool, String> {
        let target = self.rewind_target(message_id)?;
        self.abandon_rewind();
        if target.checkpoint_boundary_id.is_some() {
            self.rewind.scope_for = Some(message_id.to_string());
            self.open_overlay(Overlay::RewindScopePicker);
            return Ok(true);
        }
        self.rewind.files_outcome = Some(translate(NO_FILE_CHECKPOINT).to_string());
        self.request_rewind_fork(transport, target)?;
        Ok(false)
    }

    pub(super) fn rewind_scope_picker_items(&self) -> Vec<PickerItem> {
        RewindScope::ALL
            .into_iter()
            .map(|scope| PickerItem::new(scope.id(), scope.label()))
            .collect()
    }

    /// The scope picker's choice. With code, files are restored only once the
    /// fork has loaded, so a fork that never starts leaves files untouched.
    pub(crate) fn rewind_with_scope(
        &mut self,
        transport: &dyn AcpClientTransport,
        scope_id: &str,
    ) -> Result<(), String> {
        let message_id = self
            .rewind
            .scope_for
            .take()
            .ok_or("Choose a message to rewind to first.")?;
        let scope = RewindScope::from_id(scope_id).ok_or("Unknown rewind choice.")?;
        let target = self.rewind_target(&message_id)?;
        self.abandon_rewind();
        let session_id = self
            .session_id
            .clone()
            .ok_or("No active session yet - engine still starting.")?;
        if scope == RewindScope::ConversationOnly {
            return self.request_rewind_fork(transport, target);
        }
        let boundary_id = target
            .checkpoint_boundary_id
            .clone()
            .ok_or(translate(NO_FILE_CHECKPOINT))?;
        if scope == RewindScope::CodeOnly {
            return self.send_rewind_restore(transport, &session_id, &boundary_id, true);
        }
        self.rewind.pending_files = Some(PendingFileRestore {
            parent_session_id: session_id,
            boundary_id,
            inherited: false,
        });
        self.request_rewind_fork(transport, target)
            .inspect_err(|_| {
                self.rewind.pending_files = None;
            })
    }

    fn send_rewind_restore(
        &mut self,
        transport: &dyn AcpClientTransport,
        session_id: &str,
        boundary_id: &str,
        code_only: bool,
    ) -> Result<(), String> {
        let id = transport
            .request(
                burin_tui_protocol::method::SESSION_WORKSPACE_CHECKPOINT,
                json!({"sessionId": session_id, "action": "restore", "boundaryId": boundary_id}),
            )
            .map_err(|error| format!("Could not restore files: {error}"))?;
        self.track_command_response(id, PendingCommandResponse::RewindRestore { code_only });
        Ok(())
    }

    /// The fork confirmed whether Harn copied the parent's file history.
    pub(super) fn note_rewind_fork_created(&mut self, result: &Value) {
        if let Some(pending) = self.rewind.pending_files.as_mut() {
            pending.inherited = result
                .pointer("/workspaceCheckpoint/available")
                .and_then(Value::as_bool)
                == Some(true);
        }
    }

    /// A rewind fork did not happen. Files are restored only after the fork
    /// loads, so they were not touched; say so when the person asked for code.
    pub(super) fn rewind_fork_failed(&mut self, reason: &str) {
        let files = if self.abandon_rewind() {
            " Files were not changed."
        } else {
            ""
        };
        self.set_ui_notice_sticky(Some(format!("{reason}{files}")));
    }

    /// The one owner of an in-flight rewind's state: every path that starts a
    /// new rewind or gives up on one clears all of it, so a stale file restore
    /// can never ride along with a later fork. True when files were pending.
    pub(super) fn abandon_rewind(&mut self) -> bool {
        self.rewind.announce_after_load = None;
        self.rewind.files_outcome = None;
        self.rewind.queued_restore = None;
        self.rewind.pending_files.take().is_some()
    }

    /// Whether a rewind is still between its first request and its receipt.
    /// Refuse anything that rewinds again, switches, forks, or clears the
    /// conversation while a rewind is finishing: its files are restored only
    /// after its fork loads, and would land under whichever conversation is
    /// active then.
    pub(crate) fn refuse_while_rewinding(&mut self) -> bool {
        if !self.rewind_in_flight() {
            return false;
        }
        self.set_ui_notice(Some(REWIND_IN_FLIGHT.to_string()));
        true
    }

    pub(super) fn rewind_in_flight(&self) -> bool {
        self.rewind.announce_after_load.is_some()
            || self.rewind.pending_files.is_some()
            || self.rewind.queued_restore.is_some()
            || self
                .queued_canonical_fork
                .as_ref()
                .is_some_and(|queued| queued.carries_rewind())
            || self
                .queued_fork_to_new_session_load
                .as_ref()
                .is_some_and(|handoff| handoff.rewind_prompt.is_some())
            || self.pending_command_responses.values().any(|pending| {
                matches!(
                    pending,
                    PendingCommandResponse::RewindFork { .. }
                        | PendingCommandResponse::RewindRestore { .. }
                ) || matches!(pending, PendingCommandResponse::CanonicalForkHistory(request)
                    if request.rewind.is_some())
            })
    }

    /// Whether the session being loaded is the fork a rewind is waiting for.
    pub(super) fn rewind_awaits_load_of(&self, session_id: &str) -> bool {
        self.rewind
            .announce_after_load
            .as_ref()
            .is_some_and(|(fork, _)| fork == session_id)
    }

    /// Send the restore the loaded fork is waiting for.
    pub fn request_queued_rewind_restore(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some((session_id, boundary_id)) = self.rewind.queued_restore.take() else {
            return Ok(());
        };
        self.send_rewind_restore(transport, &session_id, &boundary_id, false)
            .inspect_err(|error| {
                self.timeline.append_message(
                    MessageRole::System,
                    format!("Files were not restored: {error}"),
                );
            })
    }

    /// Harn's restore receipt joins the transcript of the conversation now on
    /// screen. The status line holds one row, so it only points there.
    pub(super) fn accept_rewind_restore(&mut self, result: &Value, code_only: bool) {
        if result.get("available").and_then(Value::as_bool) != Some(true) {
            return self.reject_rewind_restore(&unavailable_reason(result));
        }
        let receipt = self.describe_restore_receipt(result);
        let prefix = if code_only {
            "Rewound files only."
        } else {
            "Files:"
        };
        self.timeline
            .append_message(MessageRole::System, format!("{prefix} {receipt}"));
        self.set_ui_notice_sticky(Some(
            "Rewound; what happened to files is in the transcript.".to_string(),
        ));
    }

    /// The restore was sent but its reply never arrived. Harn writes files
    /// before it replies, so some may have changed. The connection is being
    /// replaced, so the warning waits for the new session to settle.
    pub(super) fn rewind_restore_unconfirmed(&mut self) {
        self.rewind.unconfirmed_restore = true;
    }

    /// Show a lost restore's warning in the session now on screen. Every path
    /// that settles a loaded or new session calls this after its own notice.
    pub fn surface_unconfirmed_restore(&mut self) {
        if !std::mem::take(&mut self.rewind.unconfirmed_restore) {
            return;
        }
        self.timeline.append_message(
            MessageRole::System,
            translate(RESTORE_UNCONFIRMED).to_string(),
        );
        self.set_ui_notice_sticky(Some(translate(RESTORE_UNCONFIRMED).to_string()));
    }

    /// Harn answered the restore with an error. Every such reply is decided
    /// before it writes a file, so nothing was restored.
    pub(super) fn reject_rewind_restore(&mut self, message: &str) {
        let text = format!("Files were not restored: {}.", plain_restore_error(message));
        self.timeline
            .append_message(MessageRole::System, text.clone());
        self.set_ui_notice_sticky(Some(text));
    }

    fn describe_restore_receipt(&self, result: &Value) -> String {
        let paths = |key: &str| -> Vec<String> {
            result
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|entry| {
                    let path = entry.get("path").and_then(Value::as_str)?;
                    Some(match entry.get("reason").and_then(Value::as_str) {
                        Some(reason) if key == "failed" => format!("{path} ({reason})"),
                        _ => path.to_string(),
                    })
                })
                .collect()
        };
        let restored = paths("restored");
        let refused = paths("refused");
        let failed = paths("failed");
        let irreversible: Vec<String> = result
            .get("irreversible")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|effect| {
                let call_id = effect.get("call_id").and_then(Value::as_str)?;
                let class = effect
                    .get("side_effect")
                    .and_then(Value::as_str)
                    .unwrap_or("external")
                    .replace('_', " ");
                let name = self
                    .timeline
                    .tool_calls()
                    .filter(|call| call.id == call_id)
                    .last()
                    .map_or(call_id, |call| call.name.as_str());
                Some(format!("{name} ({class})"))
            })
            .collect();
        let mut parts = Vec::new();
        if restored.is_empty() && refused.is_empty() && failed.is_empty() {
            parts.push("No files changed by this conversation since that message.".to_string());
        }
        if !restored.is_empty() {
            parts.push(format!(
                "Restored {}: {}.",
                files(restored.len()),
                list(&restored)
            ));
        }
        if !refused.is_empty() {
            parts.push(format!(
                "Kept {} changed outside this conversation: {}.",
                files(refused.len()),
                list(&refused)
            ));
        }
        if !failed.is_empty() {
            parts.push(format!(
                "Could not restore {}: {}.",
                files(failed.len()),
                list(&failed)
            ));
        }
        if !irreversible.is_empty() {
            parts.push(format!("Cannot be undone: {}.", list(&irreversible)));
        }
        parts.join(" ")
    }

    pub(super) fn finish_rewind_fork(&mut self, fork_session_id: String, prompt: String) {
        self.rewind.announce_after_load = Some((fork_session_id, prompt));
    }

    pub(crate) fn announce_rewind_after_load(&mut self, loaded_session_id: &str) {
        match self.rewind.announce_after_load.take() {
            Some((session_id, prompt)) if session_id == loaded_session_id => {
                let pending = self.rewind.pending_files.take();
                if !self.composer.is_empty() {
                    let files = if pending.is_some() {
                        " Files were not changed."
                    } else {
                        ""
                    };
                    self.set_ui_notice_sticky(Some(format!("The rewind fork loaded, but your new draft was preserved. The earlier prompt remains in the parent conversation.{files}")));
                    return;
                }
                self.composer.set_text(&prompt);
                let files = match pending {
                    Some(pending) => {
                        let restore_on = if pending.inherited {
                            session_id
                        } else {
                            pending.parent_session_id
                        };
                        self.rewind.queued_restore = Some((restore_on, pending.boundary_id));
                        "Restoring files; the receipt follows.".to_string()
                    }
                    None => self
                        .rewind
                        .files_outcome
                        .take()
                        .unwrap_or_else(|| FILES_UNCHANGED.to_string()),
                };
                self.timeline
                    .append_message(MessageRole::System, format!("{REWIND_NOTICE} {files}"));
                self.set_ui_notice_sticky(Some(REWIND_STATUS.to_string()));
            }
            // Another session loaded instead: this rewind is over.
            Some(_) => {
                self.abandon_rewind();
            }
            None => {}
        }
    }
}

/// Harn's stable checkpoint classifier in plain words; raw detail stays in traces.
fn plain_checkpoint_reason(reason: &str) -> Option<&'static str> {
    match reason {
        "not_a_git_worktree" => {
            Some("this folder is not a Git repository, so Burin kept no file checkpoint")
        }
        "git_unavailable" => Some("Git is not available, so Burin kept no file checkpoint"),
        "no_checkpoint" | "unknown_boundary" => {
            Some("Burin kept no file checkpoint for that message")
        }
        _ => None,
    }
}

fn unavailable_reason(result: &Value) -> String {
    let reason = result.get("reason").and_then(Value::as_str).unwrap_or("");
    plain_checkpoint_reason(reason)
        .or_else(|| result.get("detail").and_then(Value::as_str))
        .unwrap_or("Burin kept no file checkpoint")
        .to_string()
}

/// A failed capture reaches the restore as a `classifier: detail` error.
fn plain_restore_error(message: &str) -> &str {
    message
        .split_once(':')
        .and_then(|(reason, _)| plain_checkpoint_reason(reason.trim()))
        .unwrap_or(message)
}

fn files(count: usize) -> String {
    if count == 1 {
        "1 file".to_string()
    } else {
        format!("{count} files")
    }
}

/// The receipt is a transcript row, so it names every entry.
fn list(items: &[String]) -> String {
    items.join(", ")
}

#[cfg(test)]
#[path = "rewind_flow_tests.rs"]
mod flow_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn second_quick_escape_opens_the_picker_over_anchored_prompts_only() {
        let mut app = App::new();
        let first = app.timeline.append_message(MessageRole::User, "first");
        app.timeline.append_message(MessageRole::User, "second");
        let identity = app.prompt_identity(&first);
        app.bind_user_message_anchor(Some("someone-else"), "evt-0".to_string());
        app.bind_user_message_anchor(Some(&identity), "evt-1".to_string());
        let start = Instant::now();
        assert!(!app.note_escape(start));
        assert!(app.note_escape(start + Duration::from_millis(400)));
        assert!(
            !app.note_escape(start + Duration::from_millis(600)),
            "the chord is spent"
        );
        assert!(!app.note_escape(start + Duration::from_millis(2000)));

        app.open_rewind_picker();
        assert_eq!(app.ui.overlay(), Overlay::RewindPicker);
        let targets = app.rewind_targets();
        assert_eq!(
            targets.len(),
            1,
            "the unanchored prompt cannot be forked before"
        );
        assert_eq!(targets[0].0, first);
        assert_eq!(
            targets[0].1.anchor,
            RewindAnchor::HistoryId("evt-1".to_string())
        );
        assert_eq!(
            targets[0].1.checkpoint_boundary_id.as_deref(),
            Some(identity.as_str())
        );
    }

    #[test]
    fn a_delivery_turn_carries_the_identity_bound_at_send_time() {
        let mut app = App::new();
        let echo = app.timeline.append_message(MessageRole::User, "queued");
        app.bind_delivery_identity(7, &echo, "wire-message-9");
        let identity = app.take_delivery_identity(7).expect("bound");
        assert_eq!(identity, "wire-message-9");
        app.bind_user_message_anchor(Some(&identity), "evt-9".to_string());
        assert_eq!(app.rewind_targets().len(), 1);
        assert_eq!(
            app.rewind_targets()[0].1.checkpoint_boundary_id.as_deref(),
            Some("wire-message-9")
        );
        assert!(app.take_delivery_identity(7).is_none(), "taken once");
    }

    #[test]
    fn a_replaced_delivery_keeps_its_wire_identity_and_new_prompt() {
        let mut app = App::new();
        let echo = app.timeline.append_message(MessageRole::User, "old");
        app.bind_delivery_identity(7, &echo, "wire-id");
        app.rebind_delivery_identity(7, 8, "new");
        assert!(app.take_delivery_identity(7).is_none());
        assert_eq!(app.take_delivery_identity(8).as_deref(), Some("wire-id"));
        app.bind_user_message_anchor(Some("wire-id"), "event".into());
        assert_eq!(app.rewind_targets()[0].1.prompt, "new");
        assert_eq!(
            app.rewind_targets()[0].1.checkpoint_boundary_id.as_deref(),
            Some("wire-id")
        );
    }

    #[test]
    fn code_only_restores_against_the_prompt_boundary_and_reports_what_it_kept() {
        let (transport, mut requests) = burin_tui_engine::ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("parent".to_string());
        let echo = app.timeline.append_message(MessageRole::User, "edit it");
        let identity = app.prompt_identity(&echo);
        app.bind_user_message_anchor(Some(&identity), "evt-1".to_string());

        assert_eq!(app.rewind_to(&transport, &echo), Ok(true));
        assert_eq!(app.ui.overlay(), Overlay::RewindScopePicker);
        assert!(
            requests.try_recv().is_err(),
            "nothing is sent before a scope"
        );
        app.rewind_with_scope(&transport, "code").unwrap();
        let restore = requests.try_recv().unwrap();
        assert_eq!(restore["method"], "session/workspace_checkpoint");
        assert_eq!(
            restore["params"],
            json!({"sessionId":"parent", "action":"restore", "boundaryId": identity})
        );
        assert!(requests.try_recv().is_err(), "code only does not fork");

        let receipt = json!({"available": true, "boundary_id": identity,
            "restored": [{"path": "src/lib.rs", "action": "restore"}],
            "refused": [{"path": "notes.md", "action": "refuse", "reason": "changed outside this session"}],
            "skipped": [], "failed": [],
            "irreversible": [{"call_id": "tc_9", "side_effect": "network"}]});
        assert!(app.handle_command_response(&restore["id"], &receipt));
        let notice = app
            .timeline
            .messages()
            .filter(|message| message.role == MessageRole::System)
            .last()
            .expect("the receipt joins this transcript")
            .text
            .clone();
        assert!(notice.contains("Restored 1 file: src/lib.rs."), "{notice}");
        assert!(
            notice.contains("Kept 1 file changed outside this conversation: notes.md."),
            "{notice}"
        );
        assert!(
            notice.contains("Cannot be undone: tc_9 (network)."),
            "{notice}"
        );

        let unavailable = json!({"available": false, "reason": "not_a_git_worktree",
            "detail": "not_a_git_worktree: fatal: not a git repository"});
        app.accept_rewind_restore(&unavailable, false);
        let expected = "Files were not restored: this folder is not a Git repository, so Burin kept no file checkpoint.";
        assert_eq!(app.timeline.messages().last().unwrap().text, expected);
        assert_eq!(app.ui.notice().unwrap().text, expected);
    }

    #[test]
    fn restored_history_does_not_invent_an_in_memory_file_boundary() {
        let mut app = App::new();
        let echo = app.timeline.append_message(MessageRole::User, "restored");
        let identity = app.prompt_identity(&echo);
        app.bind_user_message_anchor(Some(&identity), "old-event".into());
        assert!(app.rewind_targets()[0].1.checkpoint_boundary_id.is_some());
        app.bind_restored_prompt(echo, RewindAnchor::StoreEvent(7), None);
        assert_eq!(app.rewind_targets()[0].1.checkpoint_boundary_id, None);
    }
}
