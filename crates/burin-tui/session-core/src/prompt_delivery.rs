//! Delivery prompts this client sent that Harn has not answered yet.
//!
//! A delivery prompt (`session/prompt` with `delivery`) stays open until Harn
//! inserts its message, so its request id is the handle for everything that
//! can still happen to it: the insertion receipt, a withdrawal with
//! `$/cancel_request`, or a `-32800` when the session closes. Both the TUI
//! and the headless driver send them, and this ledger is the one place that
//! builds the frame, remembers the request, and classifies Harn's answer.

use burin_tui_protocol::{
    cancel_request_params, is_request_cancelled, method, prompt_delivery_receipt,
    request_cancelled_reason, session_prompt_delivery_params, PromptDelivery,
};
use serde_json::Value;

/// One delivery prompt Harn has not answered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingDelivery {
    pub request_id: u64,
    pub message_id: String,
    pub delivery: PromptDelivery,
    /// The message's text, for a turn this delivery opens.
    pub text: String,
    /// The whole message, images included, to hand it back.
    pub blocks: Vec<Value>,
    pub objective: Option<String>,
    /// A withdrawal went out; Harn still answers the request.
    pub withdrawn: bool,
}

/// How Harn answered a delivery prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DeliveryOutcome {
    /// The message is in the transcript.
    Inserted,
    /// Harn answered with a turn result and never inserted the message.
    NotInserted,
    /// `-32800`: withdrawn before insertion, or its session closed.
    Withdrawn { reason: Option<String> },
    /// Any other error: Harn refused the prompt.
    Refused { message: String },
}

#[derive(Clone, Debug, Default)]
pub struct PromptDeliveries {
    pending: Vec<PendingDelivery>,
}

impl PromptDeliveries {
    /// Send one delivery prompt and remember it. `message_id` is the caller's
    /// id when it already has one (a controller that named it); otherwise a
    /// fresh one is minted, so every pending message is addressable by id.
    pub fn send<E>(
        &mut self,
        request: impl FnOnce(&'static str, Value) -> Result<u64, E>,
        session_id: &str,
        delivery: PromptDelivery,
        blocks: Vec<Value>,
        message_id: Option<String>,
        objective: Option<&str>,
    ) -> Result<PendingDelivery, E> {
        let message_id = message_id.unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        let text = blocks
            .iter()
            .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|block| block.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n");
        let request_id = request(
            method::SESSION_PROMPT,
            session_prompt_delivery_params(
                session_id,
                delivery,
                blocks.clone(),
                Some(&message_id),
                objective,
            ),
        )?;
        let pending = PendingDelivery {
            request_id,
            message_id,
            delivery,
            text,
            blocks,
            objective: objective.map(str::to_string),
            withdrawn: false,
        };
        self.pending.push(pending.clone());
        Ok(pending)
    }

    /// Settle a response if it answers one of these prompts.
    pub fn settle_response(
        &mut self,
        id: &Value,
        result: &Value,
    ) -> Option<(PendingDelivery, DeliveryOutcome)> {
        let pending = self.take(id)?;
        let outcome = match prompt_delivery_receipt(result) {
            Some(_) => DeliveryOutcome::Inserted,
            None => DeliveryOutcome::NotInserted,
        };
        Some((pending, outcome))
    }

    /// Settle an error response if it answers one of these prompts.
    pub fn settle_error(
        &mut self,
        id: &Value,
        code: i64,
        message: &str,
        data: Option<&Value>,
    ) -> Option<(PendingDelivery, DeliveryOutcome)> {
        let pending = self.take(id)?;
        let outcome = if is_request_cancelled(code) {
            DeliveryOutcome::Withdrawn {
                reason: request_cancelled_reason(data).map(str::to_string),
            }
        } else {
            DeliveryOutcome::Refused {
                message: message.to_string(),
            }
        };
        Some((pending, outcome))
    }

    /// Withdraw every prompt not yet withdrawn, except `keep` (the steer a
    /// deliver-now pairs with its cancel). Send this before `session/cancel`:
    /// a pending steer survives the cancel and opens the next turn.
    ///
    /// Each prompt still owes an answer, so it stays listed until one lands.
    pub fn withdraw_all<E>(
        &mut self,
        keep: Option<u64>,
        mut notify: impl FnMut(&'static str, Value) -> Result<(), E>,
    ) -> Result<usize, E> {
        let mut withdrawn = 0;
        for pending in self
            .pending
            .iter_mut()
            .filter(|pending| !pending.withdrawn && Some(pending.request_id) != keep)
        {
            notify(
                method::CANCEL_REQUEST,
                cancel_request_params(pending.request_id),
            )?;
            pending.withdrawn = true;
            withdrawn += 1;
        }
        Ok(withdrawn)
    }

    /// Withdraw the prompt with `message_id`. `None` when no pending prompt has
    /// that id; a withdrawal already sent is not sent twice.
    pub fn withdraw<E>(
        &mut self,
        message_id: &str,
        notify: impl FnOnce(&'static str, Value) -> Result<(), E>,
    ) -> Option<Result<PendingDelivery, E>> {
        let pending = self
            .pending
            .iter_mut()
            .find(|pending| pending.message_id == message_id && !pending.withdrawn)?;
        Some(
            notify(
                method::CANCEL_REQUEST,
                cancel_request_params(pending.request_id),
            )
            .map(|()| {
                pending.withdrawn = true;
                pending.clone()
            }),
        )
    }

    /// The prompt a turn Harn opens on its own starts with: the earliest steer
    /// no turn took, else the earliest queued prompt. Harn decides; this is
    /// the same rule read from what this client sent.
    pub fn next_turn_opener(&self) -> Option<&PendingDelivery> {
        let live = |delivery| {
            self.pending
                .iter()
                .find(move |pending| !pending.withdrawn && pending.delivery == delivery)
        };
        live(PromptDelivery::Steer).or_else(|| live(PromptDelivery::Queue))
    }

    /// Whether Harn holds a prompt this client has not withdrawn.
    pub fn has_live(&self) -> bool {
        self.pending.iter().any(|pending| !pending.withdrawn)
    }

    pub fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    pub fn len(&self) -> usize {
        self.pending.len()
    }

    pub fn iter(&self) -> impl Iterator<Item = &PendingDelivery> {
        self.pending.iter()
    }

    fn take(&mut self, id: &Value) -> Option<PendingDelivery> {
        let id = id.as_u64()?;
        let index = self
            .pending
            .iter()
            .position(|pending| pending.request_id == id)?;
        Some(self.pending.remove(index))
    }
}
