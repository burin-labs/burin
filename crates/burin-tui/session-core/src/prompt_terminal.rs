use burin_tui_protocol::{HarnAgentTerminalKind, HarnAgentTerminalOwner};
use serde_json::Value;

#[cfg(test)]
mod tests;

/// Judgments and deliberate interruptions remain authoritative after a reply.
/// Incidental faults and ceilings instead follow the observed event ordering.
///
/// The incidental kinds are listed; every other kind decides. Harn grows this
/// vocabulary between releases (harn#9368), so a kind newer than these bindings
/// takes the fallback and is treated as a judgment: it is never read as a
/// natural completion.
pub fn kind_decides_regardless_of_order(kind: HarnAgentTerminalKind) -> bool {
    match kind {
        HarnAgentTerminalKind::PolicyBudget
        | HarnAgentTerminalKind::ProviderError
        | HarnAgentTerminalKind::RuntimeError
        | HarnAgentTerminalKind::Natural => false,
        // Policy judgments, unverified completion, user cancellation,
        // suspension, `Unknown`, and any unrecognized or newer kind.
        _ => true,
    }
}

/// Decide whether a terminal ends the turn or annotates an already delivered reply.
pub fn terminal_decides_turn(
    kind: Option<HarnAgentTerminalKind>,
    sealed_after_response: bool,
    has_final_response: bool,
) -> bool {
    kind.is_some_and(kind_decides_regardless_of_order)
        || !(sealed_after_response && has_final_response)
}

/// The terminal authority and ordering of one owned prompt, without its transcript.
#[derive(Clone, Debug, Default)]
pub struct PromptTerminalReceipt {
    pub terminal: Option<Value>,
    /// The owning Harn assessment, retained independently of turn delivery.
    pub goal_outcome: Option<Value>,
    pub sealed_after_response: bool,
    pub(crate) has_final_response: bool,
}

impl PromptTerminalReceipt {
    pub fn decides_turn(&self) -> bool {
        let kind = self
            .terminal
            .as_ref()
            .and_then(|terminal| terminal.get("kind"))
            .and_then(Value::as_str)
            .map(HarnAgentTerminalKind::from_wire);
        terminal_decides_turn(kind, self.sealed_after_response, self.has_final_response)
    }

    /// Adopt response metadata only when no explicit checkpoint supplied a terminal.
    /// The caller must first match the response to this receipt's prompt.
    pub fn adopt_prompt_result(&mut self, result: &Value) -> Option<HarnAgentTerminalKind> {
        if self.terminal.is_none() {
            let terminal = result.pointer("/_meta/harn/terminal")?;
            let kind: HarnAgentTerminalKind =
                serde_json::from_value(terminal.get("kind")?.clone()).ok()?;
            let owner: HarnAgentTerminalOwner =
                serde_json::from_value(terminal.get("owner")?.clone()).ok()?;
            let reason = terminal.get("reason")?.as_str()?;
            if kind.as_str().trim().is_empty()
                || owner.as_str().trim().is_empty()
                || reason.trim().is_empty()
            {
                return None;
            }
            self.sealed_after_response = self.has_final_response;
            self.terminal = Some(terminal.clone());
            self.goal_outcome = result.pointer("/_meta/harn/goal_outcome").cloned();
        }
        serde_json::from_value(self.terminal.as_ref()?.get("kind")?.clone()).ok()
    }
}
