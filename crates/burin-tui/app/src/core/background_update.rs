//! Messages from background workers to the single-threaded UI frame loop.
//!
//! Keeping this transport contract outside [`super::App`] prevents unrelated
//! worker-facing types from growing the already large application state module.

/// An update posted by background work (for example, a connected service's
/// sign-in) back to the frame loop. The loop drains these on the main thread, so
/// commands can perform long-running work without blocking the UI.
#[derive(Debug)]
pub enum BackgroundUpdate {
    /// Goal cleanup for a cleared conversation completed off the UI thread.
    SessionGoalCleared {
        session_id: String,
        result: Result<(), String>,
    },
    /// Append a notice to the transcript and status bar.
    Notice(String),
    /// `/doctor` gave the engine long enough to answer `request_id`.
    DoctorEngineOverdue { request_id: u64 },
    /// Harn had long enough to store the message of `ticket`. Its checkpoint
    /// starts without the answer, and its turn asks for the same save again.
    PromptSaveOverdue { ticket: u64 },
    /// Harn had long enough to take the message of `ticket` back out of the
    /// history.
    PromptTakeBackOverdue { ticket: u64 },
    /// A connected-service setup process finished successfully. Apply the
    /// durable enablement choice and refresh the host's next-turn projection on
    /// the UI thread; the background worker never mutates application state.
    ConnectedServiceReady {
        service: burin_tui_util::connected_services::ConnectedService,
        message: String,
    },
    /// A background-driven program runner (`/run`) needs an approval decision.
    /// The loop parks `request` on the existing approval modal; the user's
    /// choice is sent back through `reply` so the runner's own engine transport
    /// can answer its `session/request_permission`.
    ApprovalRequested {
        request: Box<burin_tui_render::ApprovalRequest>,
        reply: std::sync::mpsc::Sender<crate::commands::run_program::ProgramApprovalDecision>,
    },
    /// The pre-turn Git checkpoint for a submitted prompt finished. The loop
    /// releases [`PendingCheckpointSubmission`] to the engine (or reports why
    /// it could not). Carried as an update rather than done inline because
    /// checkpointing shells out to Git across the whole worktree, which is
    /// seconds of work the input/render thread must not spend.
    ///
    /// `ticket` names the submission the worker was started for. A worker
    /// outlives an Esc, so by the time it reports a newer prompt may be parked
    /// on its own checkpoint; only the matching submission may be released.
    PromptCheckpointReady {
        ticket: u64,
        outcome: PromptCheckpointOutcome,
    },
}

/// A submitted prompt held while its pre-turn checkpoint is being taken.
#[derive(Debug, Clone)]
pub struct PendingCheckpointSubmission {
    /// The prompt text as it will be sent (an images-only turn carries its
    /// generated label here).
    pub text: String,
    /// The ACP content blocks built from the composer's chips and images. They
    /// go back to the composer if the checkpoint fails or the user cancels, so
    /// a failure never eats their prompt.
    pub blocks: std::sync::Arc<[serde_json::Value]>,
    /// The transcript bubble echoed on Enter, retracted if the turn never
    /// starts.
    pub echoed_message_id: String,
    /// The mode shown when it was sent.
    pub mode: burin_tui_state::AgentMode,
    /// Which checkpoint worker this submission waits on. Unique per submit.
    pub ticket: u64,
    /// Whether the message is in the history already.
    pub save: PromptSave,
    /// Whether the checkpoint worker was started. It starts once: when Harn
    /// answers the save, or when that took too long.
    pub checkpoint_started: bool,
    /// The conversation it was sent in. Another one may be shown by the time
    /// Harn answers.
    pub session_id: Option<String>,
    /// Set when `/retry` sends a stored message again: the id it is stored
    /// under. Harn has its content, attachments included.
    pub retry_of: Option<String>,
}

/// How far saving a submitted message has come. Harn stores it before the
/// checkpoint starts, so closing Burin in between does not lose it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PromptSave {
    /// Not stored. Its turn brings it.
    No,
    /// Harn has been asked and has not answered.
    Asked,
    /// Harn confirmed the message is stored under its ID.
    Stored,
    /// Asked Harn to remove the stored message.
    Removing,
}

/// What the checkpoint worker found.
#[derive(Debug)]
pub enum PromptCheckpointOutcome {
    /// A checkpoint exists; its id is the undo point for this run.
    Created(String),
    /// This workspace is not a Git worktree, so there is nothing to snapshot.
    /// An ordinary state, not a failure: the prompt still goes out.
    Unavailable,
    /// Git is present but the snapshot failed. The prompt is not sent, because
    /// the user asked for a safety net and does not have one.
    Failed(String),
}
