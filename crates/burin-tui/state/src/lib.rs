//! Client-side UI state (`#1378`). Zustand stores in the TS TUI map here to plain
//! Rust state mutated on the event loop. Product/stateful logic does NOT live
//! here; it stays in harn.
//!
//! These are **light domain types** with no dependency on the `engine` or
//! `protocol` crates (which pull harn): owned structs the app holds and mutates
//! via `&mut` — no globals, no async, no `Arc`/`Mutex`. The engine maps its
//! richer events down to these store mutations in a later slice.
//!
//! Ported stores (one module each), from `tui/src/state/`:
//! - [`timeline`] <- transcript bubbles, local notices, and tool-call rows
//!   sequenced into one scrollback stream
//! - [`messages`] / [`tool_calls`] <- shared payload types used by
//!   [`TimelineStore`]
//! - [`ui`] <- the overlay / focus / notice slice of `ui-state-store.ts`
//! - [`runtime`] <- run-state of `ui-state-store.ts` + usage/cost of
//!   `message-store.ts` + mode of `config-store.ts`
//! - [`queue`] <- `queue-store.ts` (recast as an approval FIFO)
//! - [`review`] <- `review-store.ts` (staged edits + accept/discard flags)
//!
//! Out of scope for this slice:
//! - `config-store.ts` persistence (disk + IDE plist reads) — only its
//!   `AgentMode` is folded into [`runtime`]; the persisted-config port is a
//!   later slice.
//! - `tui/src/state/memory-store.ts` and `pattern-learning-store.ts` — those
//!   are harn-side (D-bucket) state, not client UI state.
//! - Disk I/O, diff/hunk computation, the agent-event ring, tool-result
//!   spooling, and overlay-specific pane cursors (engine / render concerns).

pub mod density;
pub mod messages;
pub mod notice_class;
pub mod queue;
pub mod review;
pub mod runtime;
pub mod session_recap;
pub mod session_timeline;
pub mod skills;
pub mod status_line_detail;
pub mod timeline;
pub mod tool_calls;
pub mod tool_vocabulary;
mod transcript_density_generated;
pub mod transcript_markdown;
pub mod transcript_projection;
pub mod ui;

pub use burin_tui_protocol::{
    ACPInferenceSpeedUpdateMetaHarn as InferenceSpeedSample, ContextTokenBreakdown,
    ContextTokenSegment, GuidanceFile, GuidanceResolution, CONTEXT_TOKEN_BREAKDOWN_SCHEMA,
};
pub use density::TranscriptDensity;
pub use messages::{DraftState, Message, MessageRole};
pub use notice_class::{
    classify, notice_visible_at, NoticeClass, BURIN_APPROVAL_CODE, BURIN_FIRST_RUN_CODE,
    BURIN_GOAL_OUTCOME_CODE, BURIN_REFERENCE_CODE, BURIN_REVIEW_DETAIL_CODE,
    BURIN_STEER_ACCEPTED_CODE, BURIN_TURN_CANCELLED_CODE,
};
pub use queue::{ApprovalItem, ApprovalQueue};
pub use review::{ReviewStore, StagedFile};
pub use runtime::{
    AgentMode, AgentStatus, PendingQuestion, RunningHeader, RuntimeStore, SpendLimits, Spent, Usage,
};
pub use session_recap::SessionRecapProjectionStats;
pub use session_timeline::{
    SessionTimelineCursor, SessionTimelineLink, SessionTimelineNode, SessionTimelineQuery,
    SessionTimelineReference, SessionTimelineSnapshot, SessionTimelineStore, SessionTimelineUpdate,
};
pub use skills::{ActiveSkillSnapshot, ActiveSkillStore};
pub use status_line_detail::StatusLineDetail;
pub use timeline::{
    Notice, NoticeLevel, PurposeLabel, RuntimeAdvisory, TimelineItem, TimelineKind, TimelineStore,
};
pub use tool_calls::{ToolAuthorization, ToolCallEntry, ToolResultSpool, ToolStatus};
pub use tool_vocabulary::{
    action_label, activity_phrase, authorization_marker, group_authorization_marker, group_phrase,
    humanize, plural_subject, tool_verb, ActionOutcome, GroupPhrase, ToolVerb,
};
pub use transcript_markdown::transcript_markdown;
pub use transcript_projection::{
    is_exploration_tool, is_routine_tool, observes_a_command, project, tool_group_key,
    tool_groupable, tool_needs_detail, ToolGroupKey, TranscriptBlock,
};
pub use ui::{FocusTarget, NoticeKind, Overlay, StatusNotice, UiStateStore, TRANSIENT_NOTICE_TTL};

/// Placeholder top-level app state retained for the `app`/`render` scaffold
/// crates (they read `key_count` until the real per-store wiring lands in a
/// follow-up). The real stores above are owned alongside this struct by the
/// app; folding them in is deferred to the event-loop wiring slice (#1366).
#[derive(Debug, Default, Clone)]
pub struct AppState {
    /// Keystrokes observed this session (placeholder until the real stores land).
    pub key_count: u64,
    pub last_key: Option<char>,
}

impl AppState {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record a key press. Returns the new count.
    pub fn on_char(&mut self, c: char) -> u64 {
        self.key_count += 1;
        self.last_key = Some(c);
        self.key_count
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_keys() {
        let mut s = AppState::new();
        assert_eq!(s.on_char('a'), 1);
        assert_eq!(s.on_char('b'), 2);
        assert_eq!(s.last_key, Some('b'));
    }
}
