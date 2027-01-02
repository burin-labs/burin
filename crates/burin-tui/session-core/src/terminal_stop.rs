//! The one reader of Harn's typed terminal checkpoint.
//!
//! Harn ends a turn with a checkpoint that already resolved the cause: `kind`
//! names the owner of the stop, `terminalClass` the fine-grained machine class,
//! `reason` its own short code, and `message` the failing boundary's own words.
//! Every one of those fields is on the same object.
//!
//! Before this, each surface read that object for itself. Headless carried all
//! of it into a composed reason string; the interactive TUI rebuilt the reason
//! from `kind` alone and threw the rest away one line before humanizing it, so
//! a person watching a failing turn was told "internal reason: provider error"
//! while the checkpoint in memory held `anthropic HTTP 401 Unauthorized
//! [auth_failure]: invalid x-api-key` (bc#8985). One checkpoint, two readers,
//! and the surface a person actually uses was the lossy one.
//!
//! Typed classes select shared product notices. Boundary messages remain in
//! the checkpoint and machine reason, where diagnostic tokens stay searchable.

use crate::{
    connection_failure_notice, key_rejected_notice, turn_stop_notice, with_other_model,
    KeyRejectionProvider,
};
use burin_tui_protocol::{HarnAgentTerminalClass, HarnAgentTerminalKind, HarnLlmErrorReason};
use serde_json::Value;

use crate::stop_class::{incomplete_reason_summary, StopEvidence};

/// Harn's typed terminal checkpoint, read once.
///
/// Every field is optional except the kind, because a checkpoint carries what
/// the failing boundary knew and nothing is invented for the ones it did not.
/// An absent message is absent, never an empty quote.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TerminalStop {
    /// Harn's terminal kind, verbatim on the wire, e.g. `provider_error`.
    pub kind: String,
    /// The fine-grained machine class, e.g. `provider_misconfigured`.
    pub class: Option<String>,
    /// Harn's own short reason code, e.g. `auth`.
    pub reason: Option<String>,
    /// Which layer owns the stop, e.g. `provider`.
    pub owner: Option<String>,
    /// The failing boundary's own words, retained verbatim in diagnostics.
    pub message: Option<String>,
    /// Provider text distinct from the message, when there is any.
    pub detail: Option<String>,
    /// The turn's failed call shows the provider refused the key. The checkpoint
    /// itself cannot say so: its `reason` is the wider `auth` category.
    pub key_rejected: bool,
    /// The canonical identifier and display name of the provider that refused the key.
    pub rejecting_provider: Option<KeyRejectionProvider>,
}

/// Harn's kind for a turn that ended on its own terms.
const NATURAL_KIND: &str = "natural";

impl TerminalStop {
    /// Read a terminal checkpoint, or `None` when there is no stop to explain.
    ///
    /// A natural terminal is `None` rather than a stop with an empty cause: a
    /// turn that finished is not a turn that failed, and returning a value here
    /// would make every caller re-test the kind to find that out.
    #[must_use]
    pub fn from_checkpoint(terminal: &Value) -> Option<Self> {
        let kind = non_empty_str(terminal, "kind")?;
        if kind == NATURAL_KIND {
            return None;
        }
        Some(Self {
            kind: kind.to_string(),
            class: non_empty_str(terminal, "terminalClass")
                .or_else(|| non_empty_str(terminal, "terminal_class"))
                .map(str::to_string),
            reason: non_empty_str(terminal, "reason").map(str::to_string),
            owner: non_empty_str(terminal, "owner").map(str::to_string),
            message: non_empty_str(terminal, "message").map(str::to_string),
            detail: non_empty_str(terminal, "detail").map(str::to_string),
            key_rejected: false,
            rejecting_provider: None,
        })
    }

    /// Add what the turn's failed call said about its key.
    #[must_use]
    pub fn with_key_rejection(mut self, provider: Option<KeyRejectionProvider>) -> Self {
        self.key_rejected = true;
        self.rejecting_provider = provider;
        self
    }

    /// The machine-facing reason string: `agent_terminal_<kind> [<class>]:
    /// <message> (<detail>)`.
    ///
    /// This is the forensic spelling that goes in an envelope field and a log,
    /// where a reader wants the tokens exactly as Harn sent them. The human
    /// sentence is [`Self::summary`], and the two are deliberately different
    /// shapes rather than one string doing both jobs badly.
    #[must_use]
    pub fn machine_reason(&self) -> String {
        let mut reason = format!("agent_terminal_{}", self.kind);
        if let Some(class) = &self.class {
            reason.push_str(" [");
            reason.push_str(class);
            reason.push(']');
        }
        if let Some(message) = &self.message {
            reason.push_str(": ");
            reason.push_str(message);
        }
        if let Some(detail) = &self.detail {
            reason.push_str(" (");
            reason.push_str(detail);
            reason.push(')');
        }
        reason
    }

    /// The sentence a person reads, with recovery selected by the typed class.
    ///
    /// The typed class selects the notice; sparse checkpoints retain the kind's explanation.
    /// Boundary diagnostics remain available in the checkpoint and machine reason.
    #[must_use]
    pub fn summary(&self, evidence: &StopEvidence) -> String {
        self.summary_with_model_selector(evidence, None)
    }

    /// Project the same recovery policy with the surface's model-selection command.
    #[must_use]
    pub fn summary_with_model_selector(
        &self,
        evidence: &StopEvidence,
        model_selector: Option<&str>,
    ) -> String {
        self.recovery_advice(model_selector).unwrap_or_else(|| {
            let summary =
                incomplete_reason_summary(&format!("agent_terminal_{}", self.kind), evidence);
            let model_may_help = matches!(
                HarnAgentTerminalKind::from_wire(&self.kind),
                HarnAgentTerminalKind::PolicyNoProgress
                    | HarnAgentTerminalKind::PolicyThrash
                    | HarnAgentTerminalKind::ProviderError
            );
            if model_selector.is_some() && model_may_help {
                with_other_model(&summary)
            } else {
                summary
            }
        })
    }

    /// What must change before trying again, or `None` when the class does not
    /// settle it.
    ///
    /// Typed facts decide. Unknown classes ask for an update rather than guessing a transient failure.
    #[must_use]
    pub fn retry_advice(&self) -> Option<String> {
        self.recovery_advice(None)
    }

    fn recovery_advice(&self, model_selector: Option<&str>) -> Option<String> {
        let class: HarnAgentTerminalClass =
            serde_json::from_value(Value::String(self.class.as_ref()?.clone())).ok()?;
        if self.reason.as_deref().map(HarnLlmErrorReason::from_wire)
            == Some(HarnLlmErrorReason::NetworkError)
        {
            return Some(connection_failure_notice(model_selector).transcript);
        }
        if self.key_rejected && class == HarnAgentTerminalClass::ProviderMisconfigured {
            return Some(
                key_rejected_notice(self.rejecting_provider.as_ref(), model_selector).transcript,
            );
        }
        Some(turn_stop_notice(&class, model_selector, self.message.as_deref()).transcript)
    }
}

/// A present, non-blank string field. Absent, non-string, and whitespace-only
/// are the same thing to a reader, so they collapse together rather than
/// producing a label with an empty bracket or a trailing colon.
fn non_empty_str<'a>(terminal: &'a Value, key: &str) -> Option<&'a str> {
    let text = terminal.get(key)?.as_str()?.trim();
    (!text.is_empty()).then_some(text)
}

#[cfg(test)]
mod tests;
