use std::time::SystemTime;

use crate::{Message, MessageRole, ToolCallEntry};

/// One item in the transcript timeline.
#[derive(Clone, Debug)]
pub struct TimelineItem {
    /// Monotonic insertion order. This is the only ordering key.
    pub seq: u64,
    /// Timestamp carried for future display only. Never sort on this field.
    pub ts: SystemTime,
    /// The renderable payload.
    pub kind: TimelineKind,
}

impl TimelineItem {
    /// A user message starts a conversational turn for recent-windowing.
    pub fn starts_turn(&self) -> bool {
        matches!(
            &self.kind,
            TimelineKind::Message(message) if message.role == MessageRole::User
        )
    }
}

/// Renderable timeline payloads.
#[derive(Clone, Debug)]
pub enum TimelineKind {
    /// A user, assistant, or system transcript message.
    Message(Message),
    /// A tool call row/card. Later lifecycle updates mutate this item in place.
    ToolCall(Box<ToolCallEntry>),
    /// A locally generated notice that is also mirrored into the status bar.
    Notice(Notice),
    /// A runtime intervention, separate from assistant and user messages.
    Advisory(RuntimeAdvisory),
    /// A section heading over the tool calls that follow it, published by Harn
    /// as a `purpose_label` event. Harn owns the wording; the TUI only draws
    /// it, and never synthesizes one from tool names.
    PurposeLabel(PurposeLabel),
}

/// A plain-language heading over a run of tool calls.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PurposeLabel {
    /// The heading text, already clamped to one line by Harn.
    pub text: String,
    /// True when a harness-side labeler wrote it rather than the agent, so the
    /// renderer can mark a heading the agent did not claim.
    pub inferred: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuntimeAdvisory {
    pub kind: String,
    pub body: String,
}

/// Severity of a scrollback [`Notice`]. `Info` is the default quiet/muted lane
/// (slash-command confirmations, status cues); `Error` marks a hard failure
/// (a stopped turn, an engine exit) so the renderer sets it apart from both
/// assistant prose and ordinary notices instead of letting it read as just
/// another dim status line (burin#4814).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum NoticeLevel {
    /// A quiet, muted status/confirmation line.
    #[default]
    Info,
    /// A hard failure surfaced distinctly (color + marker) in the transcript.
    Error,
}

/// A local status/event line rendered into scrollback.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notice {
    /// Human-readable one-line or multi-line notice body.
    pub text: String,
    /// Presentation severity; drives the transcript styling.
    pub level: NoticeLevel,
    /// The emitting diagnostic's stable code, when it had one (Harn pipeline
    /// logs carry `fields.code`, e.g. `HARN-CAP-008`).
    ///
    /// Carried as a field rather than recovered from `text` because a renderer
    /// that groups rows by matching prose starts guessing the moment the
    /// wording changes, and the wording is not ours.
    pub code: Option<String>,
}
