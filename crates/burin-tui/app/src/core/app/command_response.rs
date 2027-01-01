//! Pending slash-command response identities and their presentation.

use burin_tui_util::workspace_anchor;
use serde_json::Value;

use super::super::restore::session_id_from_restore_result;
use super::canonical_fork;

impl super::App {
    /// Request ids belong to one runtime connection. An abandoned request must
    /// not keep a control waiting after a replacement connection starts.
    pub fn retire_pending_command_responses(&mut self) {
        let ids: Vec<_> = self.pending_command_responses.keys().copied().collect();
        for id in ids {
            // A dispatched restore may have written files before its reply
            // was lost, so it is unconfirmed, never refused.
            if matches!(
                self.pending_command_responses.get(&id),
                Some(PendingCommandResponse::RewindRestore { .. })
            ) {
                self.pending_command_responses.remove(&id);
                self.rewind_restore_unconfirmed();
                continue;
            }
            let _ = self.handle_command_error(
                &Value::from(id),
                "The runtime connection ended before the result was confirmed.",
                None,
            );
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PendingCommandResponse {
    /// `/pending`: Harn's list of messages it has not inserted yet.
    PendingPrompts,
    /// `/doctor`: any answer shows that the engine is running.
    Doctor,
    /// Storing a message before its checkpoint, by checkpoint ticket.
    SavePrompt {
        ticket: u64,
        echoed_message_id: String,
        typed_prompt: String,
    },
    /// Removing a stored message the person took back.
    TakeBackPrompt {
        ticket: u64,
        echoed_message_id: String,
        typed_prompt: String,
    },
    CanonicalForkHistory(canonical_fork::CanonicalForkRequest),
    ForkSession,
    WorkspaceAnchor(workspace_anchor::WorkspaceAnchorCommand),
    RestoreToolCall {
        tool_call_id: String,
    },
    ReviewRestore(super::super::review_apply::ReviewRestoreRequest),
    ForkToNewSession {
        source_session_id: String,
        reanchor: workspace_anchor::WorkspaceAnchorCommand,
    },
    /// Esc-Esc rewind: switch to the fork and put the prompt back.
    RewindFork {
        source_session_id: String,
        prompt: String,
    },
    /// Esc-Esc rewind: Harn's workspace restore receipt.
    RewindRestore {
        code_only: bool,
    },
    PlanMutation {
        action: PlanMutationResponse,
        session_id: String,
        document_id: String,
        expected_revision_id: String,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlanMutationResponse {
    Edit,
    AddComment,
    ReopenComment,
    ApproveAndExecute,
}

impl PendingCommandResponse {
    pub(super) fn render_success(&self, result: &Value) -> String {
        match self {
            Self::PendingPrompts => super::prompt_deliveries::render_pending_prompts(result),
            Self::Doctor => burin_tui_util::localization::translate("Engine: answers").to_string(),
            Self::CanonicalForkHistory(_) => unreachable!("history is decoded before rendering"),
            Self::ForkSession => unreachable!("fork results are validated before rendering"),
            Self::SavePrompt { .. } | Self::TakeBackPrompt { .. } => {
                unreachable!("the parked prompt takes these answers")
            }
            Self::WorkspaceAnchor(command) => command.render_response(result),
            Self::RestoreToolCall { .. } | Self::ReviewRestore(_) => {
                unreachable!("restore results are validated before rendering")
            }
            Self::ForkToNewSession { .. } => {
                let session_id = session_id_from_restore_result(result)
                    .unwrap_or_else(|| "<unknown>".to_string());
                format!("Forked session {session_id}; loading the fork.")
            }
            Self::PlanMutation { .. } => {
                unreachable!("plan mutations are decoded before generic rendering")
            }
            Self::RewindFork { .. } => unreachable!("rewind forks are validated before rendering"),
            Self::RewindRestore { .. } => {
                unreachable!("restore receipts are described before rendering")
            }
        }
    }

    pub(super) fn error_label(&self) -> &'static str {
        match self {
            Self::Doctor => burin_tui_util::localization::translate("Engine check"),
            Self::PendingPrompts => {
                burin_tui_util::localization::translate("Listing pending messages")
            }
            Self::CanonicalForkHistory(_) | Self::ForkSession => {
                burin_tui_util::localization::translate("Conversation fork")
            }
            Self::SavePrompt { .. } | Self::TakeBackPrompt { .. } => {
                unreachable!("the parked prompt takes these answers")
            }
            Self::WorkspaceAnchor(_) => {
                burin_tui_util::localization::translate("Workspace anchor command")
            }
            Self::RestoreToolCall { .. } | Self::ReviewRestore(_) => {
                burin_tui_util::localization::translate("Tool-call restore")
            }
            Self::ForkToNewSession { .. } => {
                burin_tui_util::localization::translate("Fork-to-new-session command")
            }
            Self::RewindFork { .. } => burin_tui_util::localization::translate("Rewind"),
            Self::RewindRestore { .. } => "Rewind file restore",
            Self::PlanMutation { .. } => {
                burin_tui_util::localization::translate("Plan document mutation")
            }
        }
    }
}
