//! Pending tool-approval state for the interactive modal.

use burin_tui_render::{
    ApprovalRequest, ApprovalState, Composer, STOP_CARD_REQUEST_ID, WORKSPACE_TRUST_REQUEST_ID,
};
use serde_json::Value;

/// How the host expects the approval wire reply to be shaped.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ApprovalReplyKind {
    /// Canonical ACP `session/request_permission` outcome.
    #[default]
    AcpPermission,
    /// Burin `host/call` `permission.request` consent shape:
    /// `{ approved: bool, reason: string }`.
    CommandConsent,
    /// `host/call` `interaction.ask`: the answer as text.
    Question { multiple: bool },
}

/// A card that waits for the open one to be answered.
pub(crate) enum WaitingApproval {
    /// Read again when its turn comes, so "allow for this session" on the
    /// card before it, or a file changed since, counts.
    Request {
        session: Option<String>,
        prompt: Option<u64>,
        id: Value,
        method: String,
        params: Value,
    },
    Card(Box<PendingApproval>),
}

/// A pending tool-approval request plus the wire `id` we must answer and the
/// modal cursor. The app builds this off a host permission request; the loop
/// drives `state` with the keyboard and answers `wire_id` once the user chooses.
pub struct PendingApproval {
    /// The view model the modal renders.
    pub request: ApprovalRequest,
    /// Cursor / highlight state for the option list.
    pub state: ApprovalState,
    /// The JSON-RPC id of the permission request we must reply to (echoed
    /// verbatim so harn matches the blocked waiter).
    pub wire_id: Value,
    /// Wire reply shape — ACP permission outcome or command-consent dict.
    pub reply_kind: ApprovalReplyKind,
    /// When set, the approval was raised by a background program runner
    /// (`/run`) rather than the main engine: the user's grant/deny goes back
    /// through this channel (the runner answers its own engine) instead of the
    /// main `transport`. `wire_id` is `Null` in that case.
    pub program_reply:
        Option<std::sync::mpsc::Sender<crate::commands::run_program::ProgramApprovalDecision>>,
    /// The call reached `ask` because the workspace is untrusted, so granting
    /// it is a decision about the FOLDER, not about this one call (bc#8953).
    ///
    /// Answering yes records workspace trust before the call is allowed. That
    /// is what lets the running turn continue: the per-request seam is the only
    /// place a mid-turn grant can enter, because the turn's policy document was
    /// projected once at its start and never re-read.
    pub grants_workspace_trust: bool,
    /// The command this card decides, when it decides one. "Allow for this
    /// session" remembers exactly this text, the key the IDE captures too, so
    /// the grant never covers a command the person did not see (bc#9629).
    pub session_command: Option<String>,
    /// The tool call this card asks about, when it asks about one.
    pub tool_call_id: Option<String>,
}

/// A yes on one call's card, waiting to answer that call's command gate.
#[derive(Clone, Debug)]
pub struct CardApproval {
    pub tool_call_id: String,
    pub tool_name: String,
    pub command: String,
}

impl PendingApproval {
    /// Whether this card owns `↑/↓`, `Enter`, and `Esc` right now.
    ///
    /// A tool approval is modal and always does. The session-open workspace
    /// trust card claims those keys only while the composer is empty, the state
    /// it opens in; once there is a draft the composer wins, so `Enter` sends
    /// the draft and the arrows move within it. The spend stop card likewise
    /// never answers an `Enter` pressed over a draft: that `Enter` was meant
    /// for the prompt, and answering the card with it once raised the cap
    /// (bc#9660). The draft is held, neither sent nor discarded, until the
    /// card is answered. Project-access cards use that same draft guard.
    /// Key routing and the card's footer both read this, so
    /// the footer never advertises a key the router hands elsewhere (bc#8960).
    pub fn owns_navigation(&self, composer: &Composer) -> bool {
        let card_yields_to_draft = matches!(
            self.request.request_id.as_str(),
            WORKSPACE_TRUST_REQUEST_ID
                | STOP_CARD_REQUEST_ID
                | super::app::project_permissions::PROJECT_PERMISSIONS_REQUEST
                | super::app::folder_consent::FOLDER_CONSENT_REQUEST
        );
        !card_yields_to_draft || composer.is_empty()
    }
}
