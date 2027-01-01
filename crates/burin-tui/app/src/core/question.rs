//! A question from the model, asked on the approval card.

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, HostResponse};
use burin_tui_render::approval::QUESTION_REQUEST;
use burin_tui_render::{ApprovalOption, ApprovalRequest, ApprovalState};
use burin_tui_state::AgentStatus;
use burin_tui_util::localization::translate;
use burin_tui_util::notification_config::NotificationEvent;
use serde_json::{json, Value};

use super::app::{App, ApprovalReplyKind, PendingApproval};

/// What the model reads when the person closes a question or stops the turn.
pub(super) const NO_ANSWER: &str = "The person closed the question without an answer. This is not permission. Do not do anything that needed a yes. Continue only with work that does not depend on the answer, or stop and say what you need to know.";

impl PendingApproval {
    pub(super) fn is_question(&self) -> bool {
        matches!(self.reply_kind, ApprovalReplyKind::Question { .. })
    }

    /// The choices the answer names: the numbers typed, or the highlighted one
    /// while nothing is typed. Any other text, such as "3 files", is an answer
    /// in the person's own words and names none.
    fn named_choices(&self, typed: &str) -> Vec<usize> {
        let count = self.request.options.len();
        if typed.is_empty() {
            return Some(self.state.selected())
                .filter(|index| *index < count)
                .into_iter()
                .collect();
        }
        let named: Option<std::collections::BTreeSet<usize>> = typed
            .split([',', ' '])
            .filter(|part| !part.is_empty())
            .map(|part| {
                part.parse()
                    .ok()
                    .filter(|number| (1..=count).contains(number))
            })
            .map(|number: Option<usize>| number.map(|number| number - 1))
            .collect();
        let several = self.reply_kind == ApprovalReplyKind::Question { multiple: true };
        named
            .filter(|named| named.len() == 1 || several)
            .map(Vec::from_iter)
            .unwrap_or_default()
    }
}

impl App {
    /// Ask on the card, with the message field empty for an answer. A message
    /// the person was writing comes back when the card closes.
    pub(super) fn open_question(&mut self, wire_id: Value, args: &Value) {
        let text = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or_default();
        let options: Vec<_> = args
            .get("options")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(|option| ApprovalOption::approve(option, option))
            .collect();
        let multiple = options.len() > 1 && args.get("multiple") == Some(&Value::Bool(true));
        let mut question = text("question").to_string();
        if multiple {
            question.push_str("\n\n");
            question.push_str(translate("Several answers are possible, for example 1, 3."));
        }
        self.composer_menu = None;
        self.draft_behind_question = Some(std::mem::take(&mut self.composer));
        self.approval = Some(PendingApproval {
            request: ApprovalRequest::with_options(QUESTION_REQUEST, "ask_user", "", options)
                .with_detail(question),
            state: ApprovalState::without_selection(),
            wire_id,
            reply_kind: ApprovalReplyKind::Question { multiple },
            program_reply: None,
            grants_workspace_trust: false,
            session_command: None,
            tool_call_id: None,
        });
        self.runtime.set_status(AgentStatus::AwaitingApproval);
        self.fire_notification(NotificationEvent::NeedsInput, 0);
    }

    /// Bring back the message that was being written, with any image pasted
    /// while the question was open: an answer is text and cannot carry it.
    pub(super) fn restore_draft_behind_question(&mut self) {
        let Some(draft) = self.draft_behind_question.take() else {
            return;
        };
        for image in std::mem::replace(&mut self.composer, draft).images() {
            self.composer.attach_image(
                &image.mime_type,
                &image.data_base64,
                image.byte_len,
                &image.source,
            );
        }
    }

    /// Show on the card what Enter would send now.
    pub(super) fn show_question_answer(&mut self) {
        let typed = self.composer.text();
        if let Some(open) = self.approval.as_mut().filter(|open| open.is_question()) {
            open.state.chosen = open.named_choices(typed.trim());
            open.state.typed = typed;
        }
    }

    /// Send the answer. Enter with nothing typed or chosen keeps the card open.
    pub(super) fn answer_question(&mut self, transport: &dyn AcpClientTransport) -> Result<()> {
        let typed = self.composer.clone().take();
        let typed = typed.trim();
        let Some(open) = self.approval.as_ref() else {
            return Ok(());
        };
        let chosen: Vec<&str> = open
            .named_choices(typed)
            .into_iter()
            .map(|index| open.request.options[index].id.as_str())
            .collect();
        let answer = if chosen.is_empty() {
            typed.to_string()
        } else {
            chosen.join("; ")
        };
        if answer.is_empty() {
            return Ok(());
        }
        if let Some(open) = self.take_pending_approval() {
            transport.respond_to_host(open.wire_id, HostResponse::Ok(json!(answer)))?;
        }
        if self.is_turn_active() {
            self.runtime.set_status(AgentStatus::Running);
        }
        Ok(())
    }
}
