//! Messages Harn stores before their turn, and sending one again.

use burin_tui_engine::AcpClientTransport;
use burin_tui_state::{Message, MessageRole, TimelineKind};
use serde_json::{json, Value};
use std::sync::Arc;

use super::super::background_update::PromptSave;
use super::{App, PendingCommandResponse};

impl App {
    /// Ask Harn to store a submitted message now. Only a prompt that would go
    /// out at once is stored early; any other waits in Burin's own queue.
    pub(in crate::core) fn request_prompt_save(
        &mut self,
        transport: &dyn AcpClientTransport,
        ticket: u64,
        echoed_message_id: &str,
        blocks: &Arc<[Value]>,
    ) -> PromptSave {
        if !self.can_prompt_now() || self.offline_demo.is_some() {
            return PromptSave::No;
        }
        let Some(session_id) = self.session_id.clone() else {
            return PromptSave::No;
        };
        let mut params =
            burin_tui_protocol::session_prompt_content_params(&session_id, blocks.to_vec());
        params["messageId"] = json!(self.prompt_identity(echoed_message_id));
        match transport.request(burin_tui_protocol::method::SESSION_SAVE_PROMPT, params) {
            Ok(id) => {
                let pending = PendingCommandResponse::SavePrompt {
                    ticket,
                    echoed_message_id: echoed_message_id.to_string(),
                    blocks: Arc::clone(blocks),
                };
                self.pending_command_responses.insert(id, pending);
                PromptSave::Asked
            }
            Err(_) => PromptSave::No,
        }
    }

    /// Ask Harn to drop the message being taken back, once it is known to be
    /// stored. Nothing follows it in the history, because no turn can start
    /// until this is settled.
    pub(in crate::core) fn request_prompt_take_back(&mut self, transport: &dyn AcpClientTransport) {
        let Some(pending) = self.prompt_take_back.as_mut() else {
            return;
        };
        let PromptSave::Stored = pending.save else {
            return;
        };
        // Asked once: the answer, an error, or the time limit ends it.
        pending.save = PromptSave::Removing;
        let ticket = pending.ticket;
        let echoed_message_id = pending.echoed_message_id.clone();
        let blocks = Arc::clone(&pending.blocks);
        let session_id = pending
            .session_id
            .clone()
            .filter(|session_id| self.session_id.as_ref() == Some(session_id));
        let request = session_id
            .zip(self.sent_prompt_identity(&echoed_message_id))
            .map(|(session_id, message_id)| {
                transport.request(
                    burin_tui_protocol::method::SESSION_TRUNCATE,
                    json!({"sessionId": session_id, "messageId": message_id}),
                )
            });
        match request {
            Some(Ok(id)) => {
                let pending = PendingCommandResponse::TakeBackPrompt {
                    ticket,
                    echoed_message_id,
                    blocks,
                };
                self.pending_command_responses.insert(id, pending);
            }
            _ => super::super::actions::finish_take_back(self, ticket, false),
        }
    }

    /// Harn refused the save of a message whose checkpoint has failed by now.
    /// It shows as staying, but no history holds it, so it cannot stay.
    pub(super) fn prompt_refused_late(&mut self, echoed_message_id: &str, blocks: &[Value]) {
        let unanswered = self.last_unanswered_prompt();
        if unanswered.is_some_and(|prompt| prompt.id == echoed_message_id) {
            self.prompt_removed_late(echoed_message_id, blocks);
        }
    }

    /// Harn confirmed a removal after the time limit, when the message already
    /// showed as staying. It is gone from the history, so it goes from the
    /// screen. Return its attachments and text ahead of any newer draft.
    pub(super) fn prompt_removed_late(&mut self, echoed_message_id: &str, blocks: &[Value]) {
        let newest = self
            .timeline
            .messages()
            .filter(|message| message.role == MessageRole::User)
            .last()
            .is_some_and(|message| message.id == echoed_message_id);
        if !self.timeline.retract_message(echoed_message_id) {
            return;
        }
        if newest {
            super::super::actions::put_back_in_composer(self, Some(echoed_message_id), blocks);
        }
    }

    /// The newest message, when the conversation ends with it and nothing is on
    /// its way to answer it. Tool rows and replies both count as an answer.
    pub(in crate::core) fn unanswered_prompt(&self) -> Option<(&Message, &str)> {
        let message_id = self.unanswered_message_id.as_deref()?;
        let prompt = self.last_unanswered_prompt()?;
        (self.sent_prompt_identity(&prompt.id) == Some(message_id)).then_some((prompt, message_id))
    }

    fn last_unanswered_prompt(&self) -> Option<&Message> {
        if self.turn_in_flight() || !self.can_prompt_now() || !self.queued_prompts.is_empty() {
            return None;
        }
        let message = self
            .timeline
            .iter()
            .rev()
            .find_map(|item| match &item.kind {
                TimelineKind::Message(message) if message.role == MessageRole::System => None,
                TimelineKind::Message(message) => Some(Some(message)),
                TimelineKind::ToolCall(_) => Some(None),
                _ => None,
            })??;
        (message.role == MessageRole::User).then_some(message)
    }

    /// Start a turn for a stored message. Harn has its content, so the prompt
    /// goes out empty and nothing is stored or shown twice.
    pub(in crate::core) fn send_prompt_again(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: &str,
        echoed_message_id: &str,
        message_id: &str,
        mode: burin_tui_state::AgentMode,
    ) -> anyhow::Result<()> {
        if self.privacy_holds_message(transport) {
            anyhow::bail!("Wait for the new privacy setting before trying again.");
        }
        let session_id = match self.session_id.clone() {
            Some(session_id) if self.can_prompt_now() => session_id,
            _ => anyhow::bail!("the conversation is not ready"),
        };
        self.timeline.begin_turn();
        self.rebind_prompt_identity(message_id, echoed_message_id);
        self.begin_turn_state(
            text,
            Some(message_id.to_string()),
            mode.or_stricter(self.runtime.mode()),
        );
        self.warn_if_shown_chat_was_deleted();
        let params = json!({"sessionId": session_id, "messageId": message_id, "prompt": []});
        self.request_turn(transport, params)
    }

    /// Whether a prompt sent now would start a turn in the shown conversation.
    fn can_prompt_now(&self) -> bool {
        self.session_id.is_some()
            && self.pending_privacy_edit.is_none()
            && self.pending_session_load.is_none()
            && self.pending_session_recap_restore.is_none()
            && self.pending_session_reset.is_none()
            && !self.session_goal_clear_pending_or_failed()
            && !self.prompt_deliveries.has_live()
            && self.session_inputs_ready()
    }
}
