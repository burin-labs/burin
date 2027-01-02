//! Messages sent to Harn as delivery prompts, and the turns Harn opens for
//! them.
//!
//! A message typed while a turn runs is a `session/prompt` with a `delivery`.
//! Harn answers it when the message is inserted, fails it with `-32800` when
//! it is withdrawn first, and opens a turn of its own for a steer the running
//! turn did not take or for a queued prompt. This module owns the client side
//! of each: the visible pending row, the answer, the withdrawal, and the
//! Harn-opened turn's start.

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_protocol::{method, session_cancel_params, PromptDelivery};
use burin_tui_session_core::{DeliveryOutcome, PendingDelivery};
use burin_tui_state::{AgentMode, MessageRole};
use burin_tui_util::session_config::{MidTurnDelivery, MidTurnPlan};
use serde_json::{json, Value};

use super::*;

/// A pending message being replaced: withdraw it, then resend the new text
/// under the same id once Harn confirms the withdrawal.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PromptReplacement {
    pub message_id: String,
    pub delivery: PromptDelivery,
    pub text: String,
    pub objective: Option<String>,
    /// Shown when the person replaced the message.
    pub mode: AgentMode,
}

impl App {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn deliver_mid_turn(
        &mut self,
        transport: &dyn AcpClientTransport,
        session_id: &str,
        text: &str,
        blocks: Vec<Value>,
        echoed_message_id: Option<String>,
        mode: AgentMode,
        plan: MidTurnPlan,
    ) -> Result<()> {
        self.send_mid_turn_delivery(
            transport,
            session_id,
            text,
            blocks,
            echoed_message_id,
            None,
            None,
            mode,
            plan,
        )
        .map(|_| ())
    }

    /// Send one delivery prompt, show its pending row, and return its request
    /// id. "Deliver now" follows the steer with `session/cancel`: the steer
    /// survives the cancel and opens the next turn.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn send_mid_turn_delivery(
        &mut self,
        transport: &dyn AcpClientTransport,
        session_id: &str,
        text: &str,
        blocks: Vec<Value>,
        echoed_message_id: Option<String>,
        message_id: Option<String>,
        objective: Option<&str>,
        mode: AgentMode,
        plan: MidTurnPlan,
    ) -> Result<u64> {
        // A running turn can't take up a stricter mode, so a message sent in
        // one stops that turn and opens its own.
        let stricter = plan.delivery == PromptDelivery::Steer && self.stricter_than_turn(mode);
        let plan = if stricter {
            MidTurnDelivery::Interrupt.plan()
        } else {
            plan
        };
        // Keep the person's text even if the engine rejects the handoff.
        let echo_id = self.ensure_prompt_echo(text, echoed_message_id.as_deref());
        let pending = self.prompt_deliveries.send(
            |method, params| transport.request(method, params),
            session_id,
            plan.delivery,
            blocks,
            message_id,
            objective,
        )?;
        self.bind_delivery_identity(pending.request_id, &echo_id, &pending.message_id);
        self.pending_steering.push(PendingSteeringMessage {
            request_id: pending.request_id,
            message_id: pending.message_id,
            delivery: plan.delivery,
            text: text.to_string(),
            mode,
            status: PendingSteeringStatus::Queued,
            turn_ended: false,
        });
        self.scroll = FOLLOW_TRANSCRIPT_TAIL;
        if plan.cancel_running_turn && self.is_turn_active() {
            transport.notify(method::SESSION_CANCEL, session_cancel_params(session_id))?;
            if stricter {
                let line = burin_tui_util::localized_format!(
                    "The running answer was stopped: your message runs in {mode} mode.",
                    mode = mode.as_str()
                );
                self.timeline.append_message(MessageRole::System, line);
            }
            self.set_notice(burin_tui_util::localization::translate(
                "Stopping the current step to deliver your message now.",
            ));
        } else if plan.delivery == PromptDelivery::Queue {
            self.set_notice(burin_tui_util::localization::translate(
                "Queued. It will start a new turn when this one ends.",
            ));
        }
        Ok(pending.request_id)
    }

    /// Whether `mode` lets a turn do less than the running one may.
    fn stricter_than_turn(&self, mode: AgentMode) -> bool {
        self.is_turn_active() && mode.or_stricter(self.turn_mode) != self.turn_mode
    }

    /// Harn answered one of this client's delivery prompts.
    pub(crate) fn settle_delivery(&mut self, pending: PendingDelivery, outcome: DeliveryOutcome) {
        if let Some(mut control) = self
            .pending_session_control_steers
            .remove(&pending.request_id)
        {
            control.ack(match &outcome {
                DeliveryOutcome::Inserted => Ok(json!({
                    "delivery": "inserted",
                    "method": method::SESSION_PROMPT,
                    "messageId": pending.message_id,
                })),
                other => Err(burin_tui_util::localized_format!(
                    "the steer was not delivered: {}",
                    undelivered_reason(other)
                )),
            });
        }
        if let Some(replacement) = self.prompt_replacements.remove(&pending.request_id) {
            match outcome {
                DeliveryOutcome::Withdrawn { .. } => {
                    self.queued_prompt_resends.push(replacement);
                }
                DeliveryOutcome::Inserted => {
                    self.set_ui_notice_sticky(Some(
                        burin_tui_util::localization::translate("That message reached the agent before it could be replaced; nothing was changed.")
                            .to_string(),
                    ));
                    self.mark_row(pending.request_id, PendingSteeringStatus::Accepted);
                }
                other => {
                    let reason = undelivered_reason(&other);
                    self.mark_row(pending.request_id, PendingSteeringStatus::Failed(reason));
                }
            }
            return;
        }
        let Some(index) = self
            .pending_steering
            .iter()
            .position(|row| row.request_id == pending.request_id)
        else {
            // A stop already withdrew the row; this is Harn's answer to that.
            return;
        };
        match outcome {
            DeliveryOutcome::Inserted => {
                let row = &mut self.pending_steering[index];
                let first = row.status != PendingSteeringStatus::Accepted;
                row.status = PendingSteeringStatus::Accepted;
                // A steer the running turn took up is a timeline fact: the
                // work below changed course because the reader said so. A
                // steer that opened a turn of its own, or a queued prompt,
                // starts that turn visibly instead.
                if first && row.delivery == PromptDelivery::Steer && !row.turn_ended {
                    self.timeline.push_coded_notice(
                        burin_tui_util::localization::translate("Steered the running turn."),
                        burin_tui_state::BURIN_STEER_ACCEPTED_CODE,
                    );
                }
            }
            DeliveryOutcome::Withdrawn { reason }
                if reason.as_deref() == Some("request_cancelled") =>
            {
                self.pending_steering.remove(index);
                self.set_ui_notice(Some(
                    burin_tui_util::localization::translate(
                        "Withdrew your message before the agent read it.",
                    )
                    .into(),
                ));
            }
            other => {
                let reason = undelivered_reason(&other);
                self.set_ui_notice_sticky(Some(burin_tui_util::localized_format!(
                    "Your message was not delivered: {reason}",
                    reason = reason
                )));
                self.pending_steering[index].status = PendingSteeringStatus::Failed(reason);
            }
        }
    }

    fn mark_row(&mut self, request_id: u64, status: PendingSteeringStatus) {
        if let Some(row) = self
            .pending_steering
            .iter_mut()
            .find(|row| row.request_id == request_id)
        {
            row.status = status;
        }
    }

    /// Withdraw every message Harn still holds and drop its row. Sent before
    /// a stop's `session/cancel`, because a pending steer survives the cancel
    /// and would open the next turn. Returns how many rows were dropped.
    pub(crate) fn withdraw_pending_deliveries(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> usize {
        let _ = self
            .prompt_deliveries
            .withdraw_all(None, |method, params| transport.notify(method, params));
        self.prompt_replacements.clear();
        self.queued_prompt_resends.clear();
        let before = self.pending_steering.len();
        self.pending_steering
            .retain(|row| row.status != PendingSteeringStatus::Queued);
        before - self.pending_steering.len()
    }

    /// The runtime or session these prompts went to is gone; no answer will
    /// come, and a new runtime reuses request ids.
    pub(crate) fn forget_prompt_deliveries(&mut self) {
        self.prompt_deliveries = Default::default();
        self.prompt_replacements.clear();
        self.queued_prompt_resends.clear();
        self.pending_steering.clear();
        for (_, mut control) in self.pending_session_control_steers.drain() {
            control.ack(Err(burin_tui_util::localization::translate(
                "the session ended before the steer was delivered",
            )
            .to_string()));
        }
    }

    /// Harn opened a turn for a delivery prompt. It starts the way a submitted
    /// prompt's turn does, minus sending the prompt.
    pub(crate) fn begin_harn_opened_turn(&mut self) {
        let opener = self
            .prompt_deliveries
            .next_turn_opener()
            .map(|opener| (opener.request_id, opener.text.clone()));
        let (opener, task) = opener.unzip();
        // Harn can hand this turn every steer that still waits, so the
        // strictest of them counts.
        let mode = self
            .pending_steering
            .iter()
            .filter(|row| {
                Some(row.request_id) == opener
                    || (row.status == PendingSteeringStatus::Queued
                        && row.delivery == PromptDelivery::Steer)
            })
            .fold(self.runtime.mode(), |mode, row| row.mode.or_stricter(mode));
        let identity = opener.and_then(|id| self.take_delivery_identity(id));
        self.timeline.finish_streaming();
        self.timeline.begin_turn();
        match task {
            Some(task) => self.begin_turn_state(&task, identity, mode),
            // Another client's prompt opened it: keep the last task rather
            // than blank it, which would drop the user turn (bc#9204).
            None => {
                let task = self.host_session_controls.turn_task();
                self.begin_turn_state(&task, None, mode);
            }
        }
        self.harn_opened_turn = Some(opener);
    }

    /// Resend replacements whose withdrawal Harn confirmed. Called from the
    /// event loop, where a transport is in hand.
    pub fn request_queued_prompt_resends(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<bool> {
        if self.queued_prompt_resends.is_empty() {
            return Ok(false);
        }
        let Some(session_id) = self.session_id.clone() else {
            return Ok(false);
        };
        while let Some(replacement) = self.queued_prompt_resends.first().cloned() {
            let mode = replacement.mode.or_stricter(self.runtime.mode());
            let delivery = if self.stricter_than_turn(mode) {
                PromptDelivery::Queue
            } else {
                replacement.delivery
            };
            let pending = self.prompt_deliveries.send(
                |method, params| transport.request(method, params),
                &session_id,
                delivery,
                vec![json!({ "type": "text", "text": replacement.text })],
                Some(replacement.message_id.clone()),
                replacement.objective.as_deref(),
            )?;
            self.queued_prompt_resends.remove(0);
            let old_request_id = if let Some(row) = self
                .pending_steering
                .iter_mut()
                .find(|row| row.message_id == replacement.message_id)
            {
                let old_request_id = row.request_id;
                row.request_id = pending.request_id;
                row.delivery = delivery;
                row.mode = mode;
                row.text = replacement.text.clone();
                row.status = PendingSteeringStatus::Queued;
                Some(old_request_id)
            } else {
                None
            };
            if let Some(old_request_id) = old_request_id {
                self.rebind_delivery_identity(
                    old_request_id,
                    pending.request_id,
                    &replacement.text,
                );
            }
            self.set_ui_notice(Some("Replaced your pending message.".to_string()));
        }
        Ok(true)
    }

    /// `/withdraw [latest|id]`.
    pub(crate) fn withdraw_pending_prompt(
        &mut self,
        transport: &dyn AcpClientTransport,
        target: Option<&str>,
    ) -> Result<Option<String>, String> {
        let row = self.pending_prompt_row(target)?;
        match self
            .prompt_deliveries
            .withdraw(&row.message_id, |method, params| {
                transport.notify(method, params)
            }) {
            Some(Ok(_)) => Ok(Some("Withdrawing your message.".to_string())),
            Some(Err(error)) => Err(burin_tui_util::localized_format!(
                "Could not reach the engine: {error}",
                error = error
            )),
            None => Err(burin_tui_util::localization::translate(
                "That message is already being withdrawn.",
            )
            .to_string()),
        }
    }

    /// `/replace [latest|id] <text>`.
    pub(crate) fn replace_pending_prompt(
        &mut self,
        transport: &dyn AcpClientTransport,
        target: Option<&str>,
        text: &str,
    ) -> Result<Option<String>, String> {
        if text.trim().is_empty() {
            return Err(burin_tui_util::localization::translate(
                "Usage: /replace [latest|id] <new text>",
            )
            .to_string());
        }
        let row = self.pending_prompt_row(target)?;
        match self
            .prompt_deliveries
            .withdraw(&row.message_id, |method, params| {
                transport.notify(method, params)
            }) {
            Some(Ok(withdrawn)) => {
                self.prompt_replacements.insert(
                    withdrawn.request_id,
                    PromptReplacement {
                        message_id: withdrawn.message_id,
                        delivery: withdrawn.delivery,
                        text: text.trim().to_string(),
                        objective: withdrawn.objective,
                        mode: self.runtime.mode(),
                    },
                );
                Ok(Some("Replacing your pending message.".to_string()))
            }
            Some(Err(error)) => Err(burin_tui_util::localized_format!(
                "Could not reach the engine: {error}",
                error = error
            )),
            None => Err(burin_tui_util::localization::translate(
                "That message is already being withdrawn.",
            )
            .to_string()),
        }
    }

    /// A pending row this client can withdraw: `latest`, or an id prefix.
    fn pending_prompt_row(&self, target: Option<&str>) -> Result<PendingSteeringMessage, String> {
        let waiting = self
            .pending_steering
            .iter()
            .filter(|row| row.status == PendingSteeringStatus::Queued);
        let found: Vec<&PendingSteeringMessage> = match target.unwrap_or("latest") {
            "latest" => waiting.rev().take(1).collect(),
            prefix => waiting
                .filter(|row| row.message_id.starts_with(prefix))
                .collect(),
        };
        match found.as_slice() {
            [row] => Ok((*row).clone()),
            [] => Err(burin_tui_util::localization::translate(
                "No message from this window is waiting for the agent. /pending lists what is.",
            )
            .to_string()),
            _ => Err(burin_tui_util::localization::translate(
                "That id matches more than one message; use more of it.",
            )
            .to_string()),
        }
    }
}

impl PendingSteeringMessage {
    /// Whether the running turn, if there is one, never gets this message.
    pub fn waits_for_next_turn(&self) -> bool {
        self.status == PendingSteeringStatus::Queued
            && (self.delivery == burin_tui_protocol::PromptDelivery::Queue || self.turn_ended)
    }
}

/// `/pending`: Harn's list of messages it has not inserted yet.
pub(super) fn render_pending_prompts(result: &Value) -> String {
    let prompts = result
        .get("prompts")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if prompts.is_empty() {
        return burin_tui_util::localization::translate("No messages are waiting for the agent.")
            .to_string();
    }
    let mut lines = vec![burin_tui_util::localized_format!(
        "Messages waiting for the agent: {count}",
        count = prompts.len()
    )];
    for prompt in &prompts {
        let id = prompt
            .get("messageId")
            .and_then(Value::as_str)
            .unwrap_or("?");
        let short_id: String = id.chars().take(8).collect();
        let when = match prompt.get("delivery").and_then(Value::as_str) {
            Some("queue") => burin_tui_util::localization::translate("next turn"),
            _ => burin_tui_util::localization::translate("this turn"),
        };
        let text = prompt
            .get("prompt")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|block| block.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join(" ");
        lines.push(format!("  {short_id}  ({when})  {text}"));
    }
    lines.push(
        burin_tui_util::localization::translate(
            "Withdraw one with /withdraw <id>, or change it with /replace <id> <text>.",
        )
        .into(),
    );
    lines.join("\n")
}

fn undelivered_reason(outcome: &DeliveryOutcome) -> String {
    match outcome {
        DeliveryOutcome::Refused { message } => message.clone(),
        _ => burin_tui_util::localization::translate(delivery_reason(outcome)).to_string(),
    }
}

fn delivery_reason(outcome: &DeliveryOutcome) -> &str {
    match outcome {
        DeliveryOutcome::Inserted => "it was delivered",
        DeliveryOutcome::NotInserted => "the turn ended before the agent read it",
        DeliveryOutcome::Withdrawn { reason } => match reason.as_deref() {
            Some("request_cancelled") => "it was withdrawn",
            Some("session_closed") => "the conversation closed first",
            Some("connection_closed") => "the engine connection closed first",
            _ => "it was withdrawn before the agent read it",
        },
        DeliveryOutcome::Refused { message } => message,
    }
}
