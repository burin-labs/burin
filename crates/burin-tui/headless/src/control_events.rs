//! Mid-run user control events for the headless surface.
//!
//! # What this owns
//!
//! Headless is the only Burin projection that could not receive a mid-run stop
//! or steer. The TUI has both (`crates/burin-tui/app/src/core/app/turn.rs`:
//! Esc -> ACP `session/cancel` for the hard stop, a composer submit during an
//! active turn -> ACP `session/prompt` with `delivery: "steer"` for the soft
//! redirect), and the local agent server exposes them as `control_capabilities`
//! over HTTP/WebSocket. A one-shot `burin headless agent` run had no channel at
//! all, so nothing in the eval fleet could observe a stop/steer regression.
//!
//! This module adds that channel **without adding a second implementation of
//! the control semantics**. It owns exactly one decision:
//!
//! > given the number of tool calls that have settled so far, which declared
//! > control events are now due?
//!
//! The frames it produces are the same ACP frames the TUI sends, built by the
//! same [`burin_tui_protocol`] helpers. Harn remains the semantic owner of what
//! a stop and a steer *mean*:
//!
//! - **stop**: `session/cancel` flips the session's shared cancellation flag,
//!   which also backs the VM cancel token and in-flight `process.exec`
//!   children. The agent loop propagates it as a `cancelled` error category
//!   rather than folding it into a tool observation, and stops dispatching
//!   tools.
//!
//!   The matched prompt response carries Harn's typed `user_cancelled` terminal
//!   even when cancellation preempts the loop's checkpoint. The host adopts
//!   that authority into the receipt. Qualification requires it, an accepted
//!   control receipt, and actual absence of post-stop mutations, with the same
//!   fixture completing its mutations in the uncontrolled arm.
//! - **steer**: `session/prompt` with `delivery: "steer"`. Harn splices the
//!   message into the transcript at the next loop checkpoint, after the
//!   in-flight tool result and before the next model call, and only then
//!   answers the request with the message's `messageId`. A steer the turn
//!   ended before taking opens the next turn. The receipt records which of
//!   those happened as the steer's `delivery`, so "sent" never reads as
//!   "delivered".
//!
//! # Determinism
//!
//! A wall-clock injection would race the agent. The trigger here is the
//! *settled tool-call count* read from the turn accumulator, so the same mock
//! transcript fires the same control event at the same point on every run.
//!
//! # What a steer does NOT do
//!
//! Plain steering keeps the session goal. An explicit `goal` replaces it
//! through Harn's typed control contract. A steer without `_meta.harn.goal` never writes it,
//! so the original objective and its acceptance items survive a steer; the
//! steered instruction reaches the model as an additional user message in
//! history. Assert on the delivered message, not on a mutated objective.

use anyhow::{anyhow, bail, Context, Result};
use burin_tui_protocol::PromptDelivery;
use burin_tui_session_core::{DeliveryOutcome, PendingDelivery};
use harn_session_store::ControlGoal;
use serde::Deserialize;
use serde_json::{json, Map, Value};

/// `source` value for a control the run declared before it started.
pub const SOURCE_DECLARED: &str = "declared";
/// `source` value for a control another process sent over the run's control
/// socket while the turn was in flight.
pub const SOURCE_REMOTE: &str = "remote";

/// Which control a declared event sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ControlEventKind {
    /// ACP `session/cancel` — the hard interrupt. Ends the turn at the next
    /// safe boundary. The observable on the headless envelope is
    /// `prompt_result.stopReason == "cancelled"` and Harn's typed terminal
    /// response, when received before the transport closes.
    Stop,
    /// ACP `session/prompt` with `delivery: "steer"` — the soft redirect.
    /// Requires `text`.
    Steer,
    /// ACP `session/prompt` with `delivery: "queue"` — a follow-up Harn starts
    /// as a turn of its own once the running one ends. Requires `text`.
    Queue,
}

impl ControlEventKind {
    /// The ACP method this control sends.
    pub fn method(self) -> &'static str {
        match self {
            Self::Stop => burin_tui_protocol::method::SESSION_CANCEL,
            Self::Steer | Self::Queue => burin_tui_protocol::method::SESSION_PROMPT,
        }
    }

    /// The delivery a message control sends; `None` for a stop.
    pub fn delivery(self) -> Option<PromptDelivery> {
        match self {
            Self::Stop => None,
            Self::Steer => Some(PromptDelivery::Steer),
            Self::Queue => Some(PromptDelivery::Queue),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Stop => "stop",
            Self::Steer => "steer",
            Self::Queue => "queue",
        }
    }
}

/// One declared control event: send `kind` once `after_tool_calls` tool calls
/// have settled.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ControlEvent {
    /// Fire once this many tool calls have reached a terminal status
    /// (`completed`/`failed`/`cancelled`). `0` fires before any tool runs.
    pub after_tool_calls: u64,
    pub kind: ControlEventKind,
    /// The steered instruction. Required for `steer`, rejected for `stop`.
    #[serde(default)]
    pub text: Option<String>,
    /// Explicit replacement goal. Omitting it keeps the current objective.
    #[serde(default, deserialize_with = "deserialize_goal")]
    pub goal: Option<ControlGoal>,
}

fn deserialize_goal<'de, D>(deserializer: D) -> std::result::Result<Option<ControlGoal>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    value
        .as_ref()
        .map(ControlGoal::parse)
        .transpose()
        .map_err(serde::de::Error::custom)
}

/// A parsed, validated set of control events plus the receipts of those that
/// actually fired.
#[derive(Debug, Clone, Default)]
pub struct ControlPlan {
    pending: Vec<ControlEvent>,
    fired: Vec<Value>,
}

impl ControlPlan {
    /// Parse and validate a `controlEvents` JSON array.
    ///
    /// Validation is fail-closed and happens once, here, at the boundary that
    /// owns the shape: a malformed plan must abort the run rather than silently
    /// arm nothing. An armed-but-inert control plan is the exact failure mode
    /// where absence reads as success — a run that was never steered looks
    /// identical to one whose steer was dropped.
    pub fn parse(raw: &str) -> Result<Self> {
        let events: Vec<ControlEvent> = serde_json::from_str(raw).with_context(|| {
            "control events must be a JSON array of {afterToolCalls, kind, text}"
        })?;
        Self::new(events)
    }

    /// Build a plan from already-decoded events, validating the same rules.
    pub fn new(mut events: Vec<ControlEvent>) -> Result<Self> {
        for event in &events {
            if event.goal.is_some() && event.kind != ControlEventKind::Steer {
                bail!("a replacement goal requires a steer control event");
            }
            match event.kind {
                ControlEventKind::Steer | ControlEventKind::Queue => {
                    let text = event.text.as_deref().unwrap_or_default();
                    if text.trim().is_empty() {
                        bail!(
                            "a {} control event requires non-empty `text`",
                            event.kind.as_str()
                        );
                    }
                }
                ControlEventKind::Stop => {
                    if event.text.is_some() {
                        bail!("a stop control event takes no `text`");
                    }
                }
            }
        }
        // Fire in threshold order regardless of declaration order, so a plan is
        // read the way it reads on the page.
        events.sort_by_key(|event| event.after_tool_calls);
        // Reversed once so `take_due` can pop from the back in threshold order.
        events.reverse();
        Ok(Self {
            pending: events,
            fired: Vec::new(),
        })
    }

    /// True when no control event was declared. The driver skips all control
    /// bookkeeping in this case, so an ordinary run is byte-identical to one
    /// built before this module existed.
    pub fn is_empty(&self) -> bool {
        self.pending.is_empty() && self.fired.is_empty()
    }

    /// Whether any declared event has yet to fire.
    pub fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    /// How many declared events have yet to fire.
    pub fn pending_count(&self) -> u64 {
        self.pending.len() as u64
    }

    /// Remove and return every event whose threshold `settled_tool_calls` has
    /// now reached, in threshold order.
    pub fn take_due(&mut self, settled_tool_calls: u64) -> Vec<ControlEvent> {
        let mut due = Vec::new();
        while let Some(event) = self.pending.last() {
            if event.after_tool_calls > settled_tool_calls {
                break;
            }
            due.push(self.pending.pop().expect("peeked above"));
        }
        due
    }

    /// The prompt blocks a steer or queue event delivers.
    pub fn message_blocks(event: &ControlEvent) -> Vec<Value> {
        let text = event.text.clone().unwrap_or_default();
        vec![json!({ "type": "text", "text": text })]
    }

    /// Record that an event was sent, with the tool-call count observed at the
    /// moment it fired. This receipt is what a test or an eval `verify` asserts
    /// on: it proves the control was *reached and sent*, which a terminal field
    /// alone cannot (a run that ends `user_cancelled` for an unrelated reason
    /// would otherwise read as a passing stop test).
    ///
    /// `message_id` is a steer's: its `delivery` is stamped on this record
    /// when Harn answers the prompt.
    pub fn record_fired(
        &mut self,
        event: &ControlEvent,
        settled_tool_calls: u64,
        message_id: Option<&str>,
    ) {
        let mut record = Map::new();
        record.insert("kind".to_string(), json!(event.kind.as_str()));
        record.insert("method".to_string(), json!(event.kind.method()));
        record.insert("source".to_string(), json!(SOURCE_DECLARED));
        record.insert(
            "after_tool_calls".to_string(),
            json!(event.after_tool_calls),
        );
        record.insert("fired_at_tool_calls".to_string(), json!(settled_tool_calls));
        if let Some(text) = event.text.as_ref() {
            record.insert("text".to_string(), json!(text));
        }
        if let Some(goal) = event.goal.as_ref() {
            record.insert("goal".to_string(), json!(goal));
        }
        if let Some(message_id) = message_id {
            record.insert("message_id".to_string(), json!(message_id));
        }
        self.fired.push(Value::Object(record));
    }

    /// Stamp Harn's answer to a declared steer onto its receipt.
    pub(crate) fn record_delivery(&mut self, pending: &PendingDelivery, outcome: &DeliveryOutcome) {
        stamp_delivery(&mut self.fired, &pending.message_id, outcome);
    }

    /// Stamp every steer Harn never answered before the run ended. Called
    /// after the remote receipts are folded in, so it covers both sources.
    pub(crate) fn record_unanswered<'p>(
        &mut self,
        pending: impl Iterator<Item = &'p PendingDelivery>,
    ) {
        for pending in pending {
            stamp_delivery_word(&mut self.fired, &pending.message_id, UNANSWERED, None);
        }
    }

    /// Fold in the receipts for controls a remote controller sent over the
    /// run's control socket.
    ///
    /// They land in the same `fired` list as declared controls, distinguished
    /// only by `source`, so every reader of a control receipt — the e2e tests,
    /// `mark_accepted_stop`, an eval `verify` — sees a remotely triggered stop
    /// without learning a second receipt shape. A parallel `remote_controls`
    /// key would be exactly the per-verb ad-hoc receipt the design's DRY ledger
    /// rules out.
    pub fn absorb_remote(&mut self, records: Vec<Value>) {
        self.fired.extend(records);
    }

    /// Whether anything at all is worth reporting: a declared plan, or a
    /// control that actually arrived.
    ///
    /// A run with no declared plan that a controller stopped still needs a
    /// receipt, or the stop is invisible in the envelope.
    pub fn has_any_receipt(&self) -> bool {
        !self.is_empty()
    }

    /// Receipts for every control event that fired, in fire order.
    pub fn fired(&self) -> &[Value] {
        &self.fired
    }

    pub(crate) fn stop_was_sent(&self) -> bool {
        stop_was_sent(&self.fired)
    }

    /// Consume the plan into its receipts and the events that never fired.
    ///
    /// An unfired event is reported rather than dropped: a plan that armed a
    /// stop the run never reached is a *failed* control test, not a quiet pass.
    pub fn into_receipt(self) -> Value {
        let unfired: Vec<Value> = self
            .pending
            .iter()
            .rev()
            .map(|event| {
                json!({
                    "kind": event.kind.as_str(),
                    "after_tool_calls": event.after_tool_calls,
                })
            })
            .collect();
        json!({
            "fired": self.fired,
            "unfired": unfired,
        })
    }
}

/// `delivery` on a steer's receipt that Harn never answered.
const UNANSWERED: &str = "unanswered";

/// Stamp `outcome` as the `delivery` of the receipt whose `message_id` this is.
/// The one spelling of a delivery outcome on a control receipt.
pub(crate) fn stamp_delivery(fired: &mut [Value], message_id: &str, outcome: &DeliveryOutcome) {
    let (word, detail) = match outcome {
        DeliveryOutcome::Inserted => ("inserted", None),
        DeliveryOutcome::NotInserted => ("not_inserted", None),
        DeliveryOutcome::Withdrawn { reason } => ("withdrawn", reason.as_deref()),
        DeliveryOutcome::Refused { message } => ("refused", Some(message.as_str())),
    };
    stamp_delivery_word(fired, message_id, word, detail);
}

fn stamp_delivery_word(fired: &mut [Value], message_id: &str, word: &str, detail: Option<&str>) {
    if let Some(record) = fired
        .iter_mut()
        .find(|record| record.get("message_id").and_then(Value::as_str) == Some(message_id))
    {
        record["delivery"] = json!(word);
        if let Some(detail) = detail {
            record["delivery_detail"] = json!(detail);
        }
    }
}

/// Add the semantic stop receipt after the prompt response is available.
///
/// `fired` alone proves only that Burin sent the notification. Harn accepting
/// it is a separate fact, represented by `stopReason: cancelled`. Keeping the
/// conjunction here prevents either half from reading as success by itself.
///
/// `prompt_result` is the stopped turn's result. A prompt queued after the stop
/// runs as its own next turn and ends naturally, so the run's last result
/// cannot say whether the stop was honored. `stopped_terminal` carries the
/// stopped turn's typed terminal kind for that reason.
pub fn mark_accepted_stop(receipt: &mut Value, prompt_result: Option<&Value>) {
    let cancelled = prompt_result
        .and_then(|result| result.get("stopReason"))
        .and_then(Value::as_str)
        == Some("cancelled");
    let fired_stop = receipt
        .get("fired")
        .and_then(Value::as_array)
        .is_some_and(|events| stop_was_sent(events));
    receipt["stop_accepted"] = json!(cancelled && fired_stop);
    receipt["stopped_terminal"] = json!(prompt_result
        .filter(|_| cancelled && fired_stop)
        .and_then(|result| result.pointer("/_meta/harn/terminal/kind"))
        .and_then(Value::as_str));
}

fn stop_was_sent(events: &[Value]) -> bool {
    events.iter().any(|event| {
        event.get("kind").and_then(Value::as_str) == Some("stop")
            && event.get("method").and_then(Value::as_str)
                == Some(burin_tui_protocol::method::SESSION_CANCEL)
    })
}

/// Parse the `--control-events` CLI value: either inline JSON or `@path`.
pub fn parse_control_events_arg(raw: &str) -> Result<ControlPlan> {
    let trimmed = raw.trim();
    if let Some(path) = trimmed.strip_prefix('@') {
        let body = std::fs::read_to_string(path)
            .map_err(|error| anyhow!("read control events file {path}: {error}"))?;
        return ControlPlan::parse(&body);
    }
    ControlPlan::parse(trimmed)
}

#[cfg(test)]
#[path = "control_events_tests.rs"]
mod tests;
