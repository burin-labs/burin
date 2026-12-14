//! ACP prompt delivery: a `session/prompt` that joins a session which may
//! already be running a turn.
//!
//! `steer` joins the running turn at its next safe point; `queue` starts a new
//! turn once the current one ends. Harn keeps the request open until the
//! message is inserted and answers it with the message's `messageId`. Before
//! insertion `$/cancel_request` withdraws it, and Harn fails the request with
//! `-32800`. Turns Harn opens for a delivery prompt have no request of ours
//! spanning them; `state_update` session updates report them instead.

use agent_client_protocol_schema::v1 as acp;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{acp_value, without_empty_text_blocks};

/// How a delivery prompt joins the session. The wire words are Harn's.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptDelivery {
    /// Join the running turn at its next safe point.
    Steer,
    /// Start a new turn after the running one ends.
    Queue,
}

impl PromptDelivery {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Steer => "steer",
            Self::Queue => "queue",
        }
    }

    pub fn from_wire(value: &str) -> Option<Self> {
        match value {
            "steer" => Some(Self::Steer),
            "queue" => Some(Self::Queue),
            _ => None,
        }
    }
}

/// `session/prompt` with a `delivery`. `message_id` is this client's id for
/// the message; Harn honors it and answers the request with it on insertion,
/// and mints one when it is absent.
///
/// Content keeps unknown or malformed blocks for Harn to validate: the blocks
/// can come from another process (the session control socket), and refusing them is the
/// runtime's decision, not a reason to panic here.
/// `objective` explicitly replaces the goal; its absence keeps the current goal.
pub fn session_prompt_delivery_params(
    session_id: &str,
    delivery: PromptDelivery,
    blocks: Vec<Value>,
    message_id: Option<&str>,
    objective: Option<&str>,
) -> Value {
    let mut params = json!({
        "sessionId": session_id,
        "prompt": without_empty_text_blocks(blocks),
        "delivery": delivery.as_str(),
    });
    if let Some(message_id) = message_id {
        params["messageId"] = json!(message_id);
    }
    if let Some(objective) = objective {
        params["_meta"] = json!({"harn": {"goal": {"objective": objective}}});
    }
    params
}

/// `$/cancel_request` for one of this client's requests.
pub fn cancel_request_params(request_id: u64) -> Value {
    acp_value(&acp::CancelRequestNotification::new(request_id as i64))
}

/// The `messageId` a delivery prompt's response carries once its message is
/// inserted. `None` means Harn answered without inserting it.
pub fn prompt_delivery_receipt(result: &Value) -> Option<&str> {
    result.get("messageId").and_then(Value::as_str)
}

/// Whether a JSON-RPC error is ACP's `-32800` request-cancelled code.
pub fn is_request_cancelled(code: i64) -> bool {
    code == i64::from(i32::from(acp::ErrorCode::RequestCancelled))
}

/// Why Harn failed a delivery prompt with `-32800`.
pub fn request_cancelled_reason(data: Option<&Value>) -> Option<&str> {
    data.and_then(|data| data.get("reason"))
        .and_then(Value::as_str)
}

/// JSON-RPC internal error, for a failed turn whose error carries no code.
const INTERNAL_ERROR: i64 = -32603;

/// A turn Harn opened or closed without a request of ours spanning it.
#[derive(Clone, Debug, PartialEq)]
pub enum HarnTurnState {
    Running,
    /// `result` has the shape a `session/prompt` response carries
    /// (`stopReason`, `_meta`), so it settles through the same path.
    Idle {
        result: Value,
    },
    /// The turn failed; the error a failed `session/prompt` would carry.
    Failed {
        code: i64,
        message: String,
        data: Option<Value>,
    },
}

/// The live turn state an `ACPStateUpdate` reports, or `None` for a replayed
/// one, which describes a past turn and must not drive a live one.
pub(crate) fn harn_turn_state(update: &Value, state: &str) -> Option<HarnTurnState> {
    if update
        .pointer("/_meta/harn/replayed")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return None;
    }
    match state {
        "running" => Some(HarnTurnState::Running),
        "idle" => Some(match update.get("error") {
            Some(error) => HarnTurnState::Failed {
                code: error
                    .get("code")
                    .and_then(Value::as_i64)
                    .unwrap_or(INTERNAL_ERROR),
                message: error
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("the turn failed")
                    .to_string(),
                data: error.get("data").cloned(),
            },
            None => {
                let mut result = json!({ "stopReason": update.get("stopReason") });
                if let Some(meta) = update.get("_meta") {
                    result["_meta"] = meta.clone();
                }
                HarnTurnState::Idle { result }
            }
        }),
        _ => None,
    }
}
