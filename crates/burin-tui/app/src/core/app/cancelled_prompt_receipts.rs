use std::collections::HashMap;

use burin_tui_session_core::{PromptTerminalReceipt, TurnAccumulator};
use serde_json::Value;

/// Receipt-only bindings for prompts already stopped locally.
/// Their responses must never be folded into a newer turn's accumulator.
#[derive(Default)]
pub(crate) struct CancelledPromptReceipts {
    pending: HashMap<u64, PromptTerminalReceipt>,
    last: Option<(u64, PromptTerminalReceipt)>,
    unacknowledged: Vec<u64>,
}

impl CancelledPromptReceipts {
    pub(crate) fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    pub(crate) fn remember(&mut self, id: u64, turn: &TurnAccumulator) {
        self.pending.insert(id, turn.prompt_terminal_receipt());
    }

    pub(crate) fn accept_response(&mut self, id: u64, result: &Value) -> bool {
        let Some(mut turn) = self.pending.remove(&id) else {
            return false;
        };
        turn.adopt_prompt_result(result);
        if turn.terminal.is_none() {
            self.unacknowledged.push(id);
            self.unacknowledged.sort_unstable();
        }
        self.last = Some((id, turn));
        true
    }

    /// An RPC error settled the request, but supplied no terminal acknowledgement.
    pub(crate) fn accept_error(&mut self, id: u64) -> bool {
        if self.pending.remove(&id).is_none() {
            return false;
        }
        self.unacknowledged.push(id);
        self.unacknowledged.sort_unstable();
        true
    }

    /// A disconnected transport cannot acknowledge its pending prompts later.
    /// Retain their identities as unmeasured, rather than inventing terminals.
    pub(crate) fn close_transport(&mut self) {
        self.unacknowledged
            .extend(self.pending.drain().map(|(id, _)| id));
        self.unacknowledged.sort_unstable();
    }

    /// Inspect the receipt bindings without exposing them to the live turn.
    /// Harn owns durable terminal history; these diagnostics cover this client.
    pub(crate) fn diagnostic_lines(&self) -> Vec<String> {
        if self.pending.is_empty() && self.last.is_none() && self.unacknowledged.is_empty() {
            return Vec::new();
        }
        let mut pending = self.pending.keys().copied().collect::<Vec<_>>();
        pending.sort_unstable();
        let mut lines = vec![format!(
            "Stop responses in this client: {} pending {:?}, {} unmeasured {:?}",
            pending.len(),
            pending,
            self.unacknowledged.len(),
            self.unacknowledged
        )];
        if let Some((id, receipt)) = &self.last {
            lines.push(match &receipt.terminal {
                Some(terminal) => {
                    let terminal =
                        burin_tui_util::secret_redaction::redact_secrets_in_value(terminal);
                    burin_tui_util::localized_format!(
                        "Last received Stop response for prompt {id}: {terminal}",
                        id = id,
                        terminal = terminal
                    )
                }
                None => burin_tui_util::localized_format!(
                    "Last received Stop response for prompt {id}: terminal unmeasured",
                    id = id
                ),
            });
        }
        lines
    }

    #[cfg(test)]
    pub(crate) fn last_terminal(&self) -> Option<(u64, Option<&Value>)> {
        self.last
            .as_ref()
            .map(|(id, turn)| (*id, turn.terminal.as_ref()))
    }

    #[cfg(test)]
    pub(crate) fn unacknowledged(&self) -> &[u64] {
        &self.unacknowledged
    }
}
