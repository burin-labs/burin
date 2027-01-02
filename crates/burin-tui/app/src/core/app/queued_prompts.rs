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
}

pub(super) enum PromptQueueOrigin {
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
        self.timeline
            .append_message(burin_tui_state::MessageRole::User, text)
    }

    pub(super) fn enqueue_prompt(
        &mut self,
        text: &str,
        blocks: Vec<Value>,
        existing: Option<String>,
        origin: PromptQueueOrigin,
    ) {
        let queued = QueuedPrompt {
            text: text.to_owned(),
            blocks,
            target_session_id: self.queued_prompt_target(),
            echoed_message_id: self.ensure_prompt_echo(text, existing.as_deref()),
        };
        match origin {
            PromptQueueOrigin::New => self.queued_prompts.push(queued),
            PromptQueueOrigin::Retry => self.queued_prompts.insert(0, queued),
        }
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

    /// Remember that Burin wrote `text`, for the command line being run or, when
    /// there is none, of its own accord.
    pub(crate) fn note_burin_wrote(&mut self, text: &str) {
        self.typed_for
            .insert(text.trim().to_string(), self.command_line.clone());
    }

    /// What the person typed to send these blocks; `None` when Burin sent them
    /// of its own accord.
    pub(crate) fn typed_text(&self, blocks: &[Value]) -> Option<String> {
        let sent = blocks.iter().find(|block| block["type"] == "text");
        let sent = sent.and_then(|block| block["text"].as_str()).unwrap_or("");
        self.typed_for
            .get(sent)
            .cloned()
            .unwrap_or_else(|| Some(sent.to_string()))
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
                    && self.typed_text(&prompt.blocks).is_some()
            });
        self.queued_prompts = rest;
        for prompt in here.iter().rev() {
            self.timeline.retract_message(&prompt.echoed_message_id);
            crate::core::actions::put_back_in_composer(self, &prompt.blocks);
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
