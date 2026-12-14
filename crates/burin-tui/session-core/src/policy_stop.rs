//! What a turn's stop says when a policy, not the runtime, ended it: the
//! permission policy that denied tool calls, or the privacy setting that kept a
//! model request on the machine. Both surfaces read their words from here.
//!
//! Split out of `stop_class.rs`, which classifies stops; this module only
//! words the two policy stops and their remedies.

use burin_tui_util::localization::translate;
use serde_json::Value;

/// The sentence for a terminal checkpoint whose class says the permission
/// policy, not the runtime, ended the turn. `None` when the checkpoint is not a
/// policy stop, leaving [`incomplete_reason_summary`] to handle it.
///
/// Harn reports a denial-driven stop as `kind: "runtime_error"` carrying
/// `terminalClass: "tool_policy_rejected"`. Humanizing on `kind` alone renders
/// it "internal reason: runtime error" — which tells a user their session
/// crashed when in fact their tool calls were refused, and sends them to a bug
/// report instead of to the permission that would fix it. The class is the
/// authority here; `kind` is the coarser field and must not outrank it.
///
/// `untrusted_workspace` is the caller's read of the effective policy, not a
/// guess from the checkpoint text: the checkpoint says a denial repeated, never
/// which rule denied it, so the remedy has to come from the policy in force.
#[must_use]
pub fn policy_stop_summary(
    terminal: &Value,
    untrusted_workspace: bool,
    surface: PolicyStopSurface,
) -> Option<String> {
    let class = terminal
        .get("terminalClass")
        .or_else(|| terminal.get("terminal_class"))
        .and_then(Value::as_str);
    let reason = terminal.get("reason").and_then(Value::as_str);
    let repeated_denial = reason == Some(REPEATED_DENIAL_REASON);
    if class != Some(TOOL_POLICY_TERMINAL_CLASS) && !repeated_denial {
        return None;
    }
    Some(policy_stop_sentence(repeated_denial) + policy_stop_remedy(untrusted_workspace, surface))
}

/// The words for a turn whose model request the person's privacy setting
/// refused, and the way out on `surface`.
///
/// Harn reports this refusal under the permission-policy terminal class, so
/// without the typed refusal the reader was told a tool call was denied and
/// sent to `/permissions`, which governs nothing here (bc#10615). Nothing was
/// sent, so the sentence says that first.
#[must_use]
pub fn inference_refusal_summary(
    refusal: &burin_tui_protocol::IterationProviderError,
    surface: PolicyStopSurface,
) -> String {
    inference_route_refusal_summary(
        refusal.route().as_deref(),
        surface,
        InferenceRefusalCause::PrivacyBoundary,
    )
}

/// The presentation cause supplied by the admission owner when it is known.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InferenceRefusalCause {
    PrivacyBoundary,
    DataPosture,
}

/// [`inference_refusal_summary`] for a route known before any turn ran, such
/// as the headless preflight that refuses before the session starts.
#[must_use]
pub fn inference_route_refusal_summary(
    route: Option<&str>,
    surface: PolicyStopSurface,
    cause: InferenceRefusalCause,
) -> String {
    let route = route.map_or_else(
        || translate("this model").to_string(),
        |route| format!("`{route}`"),
    );
    let remedy = match (surface, cause) {
        (PolicyStopSurface::Interactive, _) => {
            translate("Choose another model with /model, or change where requests may go in /settings.")
        }
        (PolicyStopSurface::Headless, InferenceRefusalCause::PrivacyBoundary) => {
            translate("Choose another model with --model, or review `privacy.inferenceReach` and `privacy.allowTrainingDiscounts` in ~/.burin/config.json.")
        }
        (PolicyStopSurface::Headless, InferenceRefusalCause::DataPosture) => {
            translate("Choose another model with --model, or review `data_controls_policy.default_posture` in your Harn provider configuration.")
        }
    };
    burin_tui_util::localized_format!(
        "Nothing was sent: your privacy setting does not allow requests to {route}. {remedy}",
        route = route,
        remedy = remedy,
    )
}

/// Which surface is reading a policy stop, and therefore which control it can
/// offer. The gate is the same on both; only the spelling of the way out is
/// surface-specific.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PolicyStopSurface {
    /// The terminal app: slash commands are available.
    Interactive,
    /// `burin headless agent`: flags and subcommands are the controls.
    Headless,
}

/// The remedy clause for a policy stop: what lifts the gate, said the way the
/// surface can act on it.
///
/// When workspace trust is the rule in force it is named as itself. Without
/// this the headless operator was told the permission policy denied the calls
/// and went looking at their policy, which had nothing wrong with it; the one
/// flag that lifts the gate appeared nowhere in the failure (#7868).
#[must_use]
pub fn policy_stop_remedy(untrusted_workspace: bool, surface: PolicyStopSurface) -> &'static str {
    match (untrusted_workspace, surface) {
        (true, PolicyStopSurface::Interactive) => {
            translate(" This workspace is untrusted, which denies every write, command, and network call — run /trust to allow them.")
        }
        (true, PolicyStopSurface::Headless) => {
            translate(" This workspace is untrusted, which denies every write, command, and network call. The gate is workspace trust, not the permission policy: rerun with --trust-workspace for this run, or `burin headless --project <path> permissions trust` to trust the folder.")
        }
        (false, PolicyStopSurface::Interactive) => {
            translate(" Run /permissions list to see the rules in force.")
        }
        (false, PolicyStopSurface::Headless) => {
            translate(" Run `burin headless permissions list` to see the rules in force.")
        }
    }
}

/// Harn's terminal class for a turn the permission policy ended.
pub const TOOL_POLICY_TERMINAL_CLASS: &str = "tool_policy_rejected";
/// Harn's reason for a stop caused by the same denial twice running.
pub const REPEATED_DENIAL_REASON: &str = "repeated_non_retryable_denial";

/// The shared sentence for a stop the permission policy caused, without any
/// surface-specific remedy.
///
/// One owner for the wording, because the interactive surface reads it off a
/// typed checkpoint and headless reads it off the composed `incomplete_reason`
/// string. Two wordings would let the same stop be a "policy decision" in the
/// terminal and an "internal runtime error" in a `--print-json` envelope.
pub(crate) fn policy_stop_sentence(repeated_denial: bool) -> String {
    let mut text = String::from(
        translate("The agent stopped: tool calls were denied by the permission policy. This is a policy decision, not a crash."),
    );
    if repeated_denial {
        text.push_str(translate(
            " The same denial repeated, so the loop stopped instead of retrying it.",
        ));
    }
    text
}

/// True when a composed `incomplete_reason` names a permission-policy stop.
///
/// Headless composes its reason as `agent_terminal_<kind> [<class>]: <message>`
/// in `terminal_outcome::terminal_incomplete_reason`, so the class Harn sent is
/// present in the string this reads. Matching on the class token rather than on
/// `kind` is the whole point: `kind` is `runtime_error` for a policy stop, and
/// keying on it is what produced "internal reason: runtime error".
#[must_use]
pub fn reason_names_policy_stop(reason: &str) -> bool {
    reason.contains(TOOL_POLICY_TERMINAL_CLASS) || reason.contains(REPEATED_DENIAL_REASON)
}
