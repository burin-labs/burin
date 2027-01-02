//! Prompts held until there is a session ready to take them.
//!
//! The engine opens its session asynchronously, and a conversation can be
//! loading or still sharing secrets when a person presses Enter. There is
//! nowhere to deliver the message yet, so it waits here and is sent as a new
//! turn once there is. A message typed during a running turn is not held here:
//! it goes to Harn as a delivery prompt, and Harn owns "after this turn".
//!
//! The discard is the load-bearing half. A stop that ends the turn in flight
//! and then quietly runs whatever the user had lined up behind it has not
//! stopped anything; it has deferred. Everything that empties the queue routes
//! through [`App::discard_queued_prompts`] so the count is reportable and the
//! caller can say what it threw away.

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_util::privacy_profile;
use serde_json::Value;

use super::App;

/// A submitted message waiting for its conversation to be ready.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueuedPrompt {
    pub text: String,
    pub blocks: Vec<Value>,
    /// None while startup or a clear has not selected a conversation yet.
    pub target_session_id: Option<String>,
    pub echoed_message_id: String,
    /// The mode shown when it was sent.
    pub mode: burin_tui_state::AgentMode,
}

pub(in crate::core) enum PromptQueueOrigin {
    New,
    Retry,
}

impl App {
    fn queued_prompt_target(&self) -> Option<String> {
        if self.pending_session_reset.is_some() {
            return None;
        }
        self.pending_session_load
            .as_ref()
            .map(|pending| pending.session_id.clone())
            .or_else(|| {
                self.pending_session_recap_restore
                    .as_ref()
                    .map(|pending| pending.completion.session_id.clone())
            })
            .or_else(|| self.session_id.clone())
    }

    pub(super) fn ensure_prompt_echo(&mut self, text: &str, existing: Option<&str>) -> String {
        if let Some(id) = existing {
            if self.timeline.messages().any(|message| message.id == id) {
                return id.to_owned();
            }
        }
        let typed = self
            .command_line
            .clone()
            .or_else(|| self.typed_for.remove(existing?));
        if self.queued_prompts.is_empty()
            && self.prompt_deliveries.is_empty()
            && self.stopped_messages.is_empty()
        {
            self.typed_for.clear();
        }
        let id = self
            .timeline
            .append_message(burin_tui_state::MessageRole::User, text);
        if let Some(typed) = typed {
            self.typed_for.insert(id.clone(), typed);
        }
        id
    }

    pub(in crate::core) fn enqueue_prompt(
        &mut self,
        text: &str,
        blocks: Vec<Value>,
        existing: Option<String>,
        mode: burin_tui_state::AgentMode,
        origin: PromptQueueOrigin,
    ) {
        let queued = QueuedPrompt {
            text: text.to_owned(),
            blocks,
            target_session_id: self.queued_prompt_target(),
            echoed_message_id: self.ensure_prompt_echo(text, existing.as_deref()),
            mode,
        };
        match origin {
            PromptQueueOrigin::New => self.queued_prompts.push(queued),
            PromptQueueOrigin::Retry => self.queued_prompts.insert(0, queued),
        }
    }

    /// Whether a message has to wait because the saved privacy limit is not the
    /// one the engine started with. Asked before every message, so none depends
    /// on [`App::check_workspace_trust`] having looked yet.
    pub(in crate::core) fn privacy_holds_message(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> bool {
        let Some(started) = &self.engine_privacy else {
            return false;
        };
        let saved = match privacy_profile::load() {
            Ok(saved) => saved.unwrap_or_default(),
            Err(error) => {
                self.set_ui_notice_sticky(Some(error.to_string()));
                return true;
            }
        };
        // A reply that runs under the tighter limit may finish.
        let holds = saved.is_tighter_than(started) || (saved != *started && !self.is_turn_active());
        if holds {
            self.follow_saved_privacy(transport);
        }
        holds
    }

    /// Send the oldest prompt for the active conversation after its turn ends.
    /// Called from the event loop where a transport is in hand.
    ///
    /// Returns true when a prompt was submitted, so the caller can force a
    /// repaint. One per call: each queued prompt is its own turn, and the next
    /// one waits for this one to finish the same way the first one waited.
    pub fn request_queued_prompt_delivery(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<bool> {
        // A prompt held because the engine had not opened a session yet lives
        // in this same queue, so the drain must refuse to fire until there is
        // a session to send it to. Without this the delivery removes the
        // prompt, finds no session, and parks it again with a second transcript
        // echo — one message rendered twice per attempt.
        if self.pending_privacy_edit.is_some()
            || self.pending_session_reset.is_some()
            || self.pending_session_load.is_some()
            || self.pending_session_recap_restore.is_some()
            || self.session_goal_clear_pending_or_failed()
            || self.input_sync_pending_or_failed()
            || self.session_id.is_none()
            || self.turn_in_flight()
            || self.prompt_deliveries.has_live()
            || self.queued_prompts.is_empty()
        {
            return Ok(false);
        }
        let Some(index) = self.queued_prompts.iter().position(|prompt| {
            prompt
                .target_session_id
                .as_ref()
                .is_none_or(|target| self.session_id.as_ref() == Some(target))
        }) else {
            self.set_ui_notice_sticky(Some(
                "Queued messages are waiting for a different conversation. Switch to it, or press Esc to discard them.".into(),
            ));
            return Ok(false);
        };
        let queued = self.queued_prompts.remove(index);
        self.submit_queued_prompt(transport, queued)?;
        Ok(true)
    }

    /// Send a message nobody typed, so that no stop puts it in the message box.
    pub(crate) fn send_as_burin<T>(&mut self, send: impl FnOnce(&mut Self) -> T) -> T {
        let command = self.command_line.replace(String::new());
        let sent = send(self);
        self.command_line = command;
        sent
    }

    /// Hand back everything not yet sent, for a stop or an engine restart: the
    /// put-off command, the message waiting for its checkpoint, and the queued
    /// ones. Each goes in front of the message box, so the newest goes first.
    /// Returns whether one waited for its checkpoint, and what to say about
    /// messages that could not be handed back.
    pub(crate) fn hand_back_unsent(&mut self) -> (bool, String) {
        self.put_back_deferred_conversation_command();
        let parked = crate::core::actions::cancel_pending_checkpoint_submission(self);
        self.put_back_queued_prompts();
        let dropped = self.discard_queued_prompts();
        let notice = Self::discarded_queued_prompts_notice(dropped);
        (parked, notice.unwrap_or_default())
    }

    /// Put this conversation's messages back in the message box, oldest first.
    /// Those for another conversation, or from Burin itself, stay here.
    pub(crate) fn put_back_queued_prompts(&mut self) {
        let next = self.queued_prompt_target();
        let (here, rest): (Vec<_>, Vec<_>) = std::mem::take(&mut self.queued_prompts)
            .into_iter()
            .partition(|prompt| {
                let target = &prompt.target_session_id;
                (target.is_none() || *target == next || *target == self.session_id)
                    && self
                        .typed_for
                        .get(&prompt.echoed_message_id)
                        .is_none_or(|typed| !typed.is_empty())
            });
        self.queued_prompts = rest;
        for prompt in here.iter().rev() {
            self.timeline.retract_message(&prompt.echoed_message_id);
            crate::core::actions::put_back_in_composer(
                self,
                Some(&prompt.echoed_message_id),
                &prompt.blocks,
            );
        }
    }

    /// Discard everything still held here, naming how much was dropped.
    ///
    /// A cancel is the user withdrawing the work in flight, and silently
    /// running whatever they had lined up behind it would be the opposite of
    /// stopping. A stop first takes back this conversation's messages with
    /// [`App::put_back_queued_prompts`].
    pub fn discard_queued_prompts(&mut self) -> usize {
        let dropped = self.queued_prompts.len();
        self.queued_prompts.clear();
        dropped
    }

    /// The sentence a stop appends when it threw queued messages away.
    ///
    /// Separate from the discard so the count cannot be dropped on the floor:
    /// a caller that discards and does not report is visibly not calling this.
    pub fn discarded_queued_prompts_notice(dropped: usize) -> Option<String> {
        (dropped > 0).then(|| {
            burin_tui_util::localized_format!(
                " Queued messages discarded: {dropped}.",
                dropped = dropped,
            )
        })
    }
}
