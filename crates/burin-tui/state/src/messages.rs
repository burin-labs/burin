//! Message payloads for the sequence-ordered transcript timeline.
//!
//! [`crate::TimelineStore`] owns message ordering, streaming segmentation, and
//! id assignment. This module only defines the payload shape shared by state
//! and render code.

/// Author of a transcript [`Message`]. Mirrors the TS
/// `role: "user" | "assistant" | "system"` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageRole {
    /// A user-submitted prompt bubble.
    User,
    /// An agent/assistant response bubble (may be mid-stream).
    Assistant,
    /// A system / transcript-side note (shell output, compaction summary, ...).
    System,
}

/// How the completion check has judged an assistant segment so far.
///
/// Three states rather than a boolean, because "nobody has looked yet" and
/// "looked and approved" must not render the same as each other while the
/// check is running, and neither may render as "sent back" (bc#8747).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum DraftState {
    /// No completion check has claimed this segment. The ordinary case.
    #[default]
    Settled,
    /// A completion check is running against this segment right now, so it is
    /// a candidate rather than the turn's answer.
    UnderReview,
    /// The check sent the turn back for more work. The agent has moved past
    /// this text, so whatever follows is not a contradiction of it.
    Superseded,
    /// The check rejected the reply and the turn ended there. The text is the
    /// last thing the agent said, but it is not a verified answer.
    Unverified,
}

impl DraftState {
    /// Where the reply the check read stands once the check reaches `phase`.
    ///
    /// Started makes the reply a candidate: it must not read as the turn's
    /// answer while the check can still send it back. A veto (`Retrying`)
    /// sends the turn back, so the reply is a draft the agent moved past. A
    /// rejection that ends the turn (`Failed`) leaves it unverified. A pass
    /// settles it, and so does a review that reached no verdict (`NotRun`),
    /// whose own notice says the review did not run; a label that outlived
    /// the check would be its own false claim.
    ///
    /// Keyed on this typed phase, never on notice wording, which is a
    /// product string that will be rewritten (bc#8747).
    pub fn after_review(phase: burin_tui_protocol::ReviewPhase) -> Self {
        use burin_tui_protocol::ReviewPhase;
        match phase {
            ReviewPhase::Started => Self::UnderReview,
            ReviewPhase::Retrying => Self::Superseded,
            ReviewPhase::Failed => Self::Unverified,
            ReviewPhase::Passed | ReviewPhase::NotRun => Self::Settled,
        }
    }
}

/// One transcript bubble or streaming segment.
#[derive(Clone, Debug)]
pub struct Message {
    /// Stable id (`msg-<n>`), assigned by [`crate::TimelineStore`].
    pub id: String,
    /// Author lane.
    pub role: MessageRole,
    /// Visible body. Grows while `streaming` is `true`.
    pub text: String,
    /// `true` while an assistant segment is still receiving stream deltas.
    pub streaming: bool,
    /// Where this assistant segment stands with the completion check.
    ///
    /// Distinct from `!streaming`, and that distinction is the whole point. An
    /// unsealed segment is merely unfinished, which is the ordinary state of
    /// every reply mid-stream. This says whether the turn is still deciding
    /// the reply is good enough, and whether it decided no (bc#8747).
    ///
    /// Driven by the typed judge phase, never by matching notice prose: the
    /// wording is a product string that will be rewritten, and a renderer that
    /// keyed on it would silently stop marking anything.
    pub draft_state: DraftState,
    /// Wall-clock the turn took, in milliseconds, recorded on the LAST assistant
    /// segment of a completed turn (`None` on every other message). The
    /// transcript renders it as a dim `· worked for 36s` suffix on the `Burin`
    /// header when [`crate::MessageRole::Assistant`] and the render config opts
    /// in. Set once at turn finalize; never mutated after.
    pub turn_duration_ms: Option<u64>,
}

impl Message {
    /// Construct a finalized (non-streaming) message.
    pub fn new(id: impl Into<String>, role: MessageRole, text: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            role,
            text: text.into(),
            streaming: false,
            draft_state: DraftState::Settled,
            turn_duration_ms: None,
        }
    }
}
