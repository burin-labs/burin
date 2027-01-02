//! How the host answers a `session/request_permission`.
//!
//! Split from the responder because it is a policy question rather than a
//! transport one: the responder always answers, and this decides what the
//! answer is. One place to read for the interactive modal, the headless
//! fail-closed posture, and the default.

use std::sync::Arc;

use serde_json::Value;

/// A caller-supplied permission decision: `(tool_name, raw_input) -> JSON-RPC
/// result`. Both ACP fields are optional. Used by [`PermissionPolicy::Custom`].
pub type PermissionFn = Arc<dyn Fn(Option<&str>, Option<&Value>) -> Value + Send + Sync>;

/// One ask a [`PermissionPolicy::Forward`] hands to an out-of-process
/// controller: what the call is, so the controller can decide it.
#[derive(Debug, Clone, PartialEq)]
pub struct ForwardedAsk {
    /// `tool` for an ACP `session/request_permission` the user's rules raised,
    /// `command` for a Burin command-policy consent request.
    pub kind: &'static str,
    pub tool: Option<String>,
    /// The ACP tool-call id, when the ask came from one.
    pub tool_call_id: Option<String>,
    pub raw_input: Option<Value>,
    /// Why only the person may answer, for a controller that could answer by itself.
    pub person_only: Option<String>,
}

/// A controller's answer, or the fail-closed answer given in its place.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ForwardedDecision {
    /// Allow exactly this call, once. Never a standing grant.
    AllowOnce,
    /// Refuse, with the reason the agent is told.
    Deny(String),
}

/// Who answers a forwarded ask. Implemented by the headless control socket.
///
/// `forward` blocks until the controller answers or the implementation gives
/// up. Every way of giving up (timeout, stop, endpoint gone) must return
/// [`ForwardedDecision::Deny`]: there is no path on which silence grants.
pub trait AskForwarder: Send + Sync {
    fn forward(&self, ask: ForwardedAsk) -> ForwardedDecision;
}

/// Decides the outcome of a `session/request_permission` request. Injectable so
/// the interactive TUI app can route to its approval modal while headless /
/// default auto-approves.
///
/// Kept synchronous + infallible to match
/// [`burin_tui_protocol::HostResponder::respond`]; an app
/// that needs an async modal installs [`PermissionPolicy::NeedsUi`] and answers
/// the request itself off the `RenderEvent::HostRequest` stream, overriding this
/// responder for that one method.
#[derive(Clone, Default)]
pub enum PermissionPolicy {
    /// Auto-approve every tool. The headless default. Emits the canonical
    /// nested outcome `{ outcome: { outcome: "selected", optionId } }`.
    #[default]
    AutoApprove,
    /// Deny every tool with a fixed reason. Useful for a strict read-only mode.
    DenyAll(String),
    /// The app drives approvals itself. This responder returns the supplied
    /// "needs UI" sentinel if the modal path is ever bypassed.
    NeedsUi(Value),
    /// A caller-supplied closure. Receives optional `(tool_name, raw_input)` and
    /// returns the JSON-RPC result `Value`.
    Custom(PermissionFn),
    /// Hand the ask to an out-of-process controller and wait for its answer.
    /// An unanswered ask is refused by the forwarder, never granted.
    Forward(Arc<dyn AskForwarder>),
}

impl std::fmt::Debug for PermissionPolicy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PermissionPolicy::AutoApprove => write!(f, "PermissionPolicy::AutoApprove"),
            PermissionPolicy::DenyAll(reason) => {
                write!(f, "PermissionPolicy::DenyAll({reason:?})")
            }
            PermissionPolicy::NeedsUi(v) => write!(f, "PermissionPolicy::NeedsUi({v})"),
            PermissionPolicy::Custom(_) => write!(f, "PermissionPolicy::Custom(<fn>)"),
            PermissionPolicy::Forward(_) => write!(f, "PermissionPolicy::Forward(<controller>)"),
        }
    }
}

impl PermissionPolicy {
    /// Resolve a `session/request_permission` request to its JSON-RPC result.
    /// Built-in grants/denials use the canonical nested outcome; a `Custom`
    /// policy returns its caller-supplied result verbatim.
    pub(crate) fn decide(&self, request: &burin_tui_protocol::DecodedPermissionRequest) -> Value {
        let refuse = |fields: &burin_tui_protocol::PermissionRequestFields, reason: &str| {
            fields
                .preferred_reject_option_id()
                .map(|id| burin_tui_protocol::permission_refused_outcome(id, reason))
        };
        request.resolve_or_cancel(|fields| match (self, &fields.person_only) {
            (PermissionPolicy::AutoApprove | PermissionPolicy::DenyAll(_), Some(rule)) => refuse(
                fields,
                format!("{rule} Nobody is here to answer, so the call was refused.").trim(),
            ),
            (PermissionPolicy::AutoApprove, None) => fields
                .preferred_allow_option_id()
                .map(burin_tui_protocol::permission_selected_outcome),
            // A refusal is a decision, not an abandoned request. Fall back to
            // `cancelled` only when the request offered no rejection option.
            (PermissionPolicy::DenyAll(reason), None) => refuse(fields, reason),
            (PermissionPolicy::NeedsUi(sentinel), _) => Some(sentinel.clone()),
            (PermissionPolicy::Custom(f), _) => {
                Some(f(fields.tool_name.as_deref(), fields.raw_input.as_ref()))
            }
            (PermissionPolicy::Forward(forwarder), _) => match forwarder.forward(ForwardedAsk {
                kind: "tool",
                tool: fields.tool_name.clone(),
                tool_call_id: Some(fields.tool_call_id.clone()),
                raw_input: fields.raw_input.clone(),
                person_only: fields.person_only.clone(),
            }) {
                ForwardedDecision::AllowOnce => fields
                    .preferred_allow_option_id()
                    .map(burin_tui_protocol::permission_selected_outcome),
                ForwardedDecision::Deny(reason) => refuse(fields, &reason),
            },
        })
    }
}
