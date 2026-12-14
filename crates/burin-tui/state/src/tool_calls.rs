//! Tool-call payloads for the sequence-ordered transcript timeline.
//!
//! [`crate::TimelineStore`] owns per-call ordering and lifecycle updates. This
//! module defines the compact state the render layer needs for each row/card.

use std::time::{Duration, SystemTime};

/// Lifecycle status of a single tool call. Aligns with the render crate's
/// `ToolStatus` display states, plus a dedicated parse-aborted terminal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum ToolStatus {
    /// Queued / parsing args; not yet executing. Renders dim.
    #[default]
    Pending,
    /// Executing now. Renders yellow.
    Running,
    /// Completed successfully. Renders green.
    Ok,
    /// Failed. Renders red.
    Error,
    /// Parse aborted before execution; the call never ran.
    ParseAborted,
    /// The person stopped the turn while this call ran. It neither finished
    /// nor failed, and Harn could not say whether it took effect.
    Interrupted,
}

impl ToolStatus {
    /// `true` for every status a call cannot leave.
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            ToolStatus::Ok | ToolStatus::Error | ToolStatus::ParseAborted | ToolStatus::Interrupted
        )
    }

    /// What a person's row must say happened: still going, done, or not done.
    ///
    /// A status is the runtime's five-state lifecycle; an outcome is the three
    /// things wording can claim. `ParseAborted` is a failure here because the
    /// call never ran, which is the same fact for a reader as an error.
    pub fn action_outcome(self) -> crate::ActionOutcome {
        match self {
            ToolStatus::Pending | ToolStatus::Running => crate::ActionOutcome::InFlight,
            ToolStatus::Ok => crate::ActionOutcome::Succeeded,
            ToolStatus::Error | ToolStatus::ParseAborted => crate::ActionOutcome::Failed,
            ToolStatus::Interrupted => crate::ActionOutcome::Interrupted,
        }
    }

    /// Canonical lifecycle label for on-disk artifacts (conversation
    /// snapshot/patch and feedback records). This is the single source for the
    /// status vocabulary so surfaces that persist the same contract cannot drift
    /// (the persistence and feedback writers previously spelled `Ok`/`Error` two
    /// different ways).
    pub fn label(self) -> &'static str {
        match self {
            ToolStatus::Pending => "pending",
            ToolStatus::Running => "running",
            ToolStatus::Ok => "completed",
            ToolStatus::Error => "failed",
            ToolStatus::ParseAborted => "parse_aborted",
            ToolStatus::Interrupted => "interrupted",
        }
    }
}

/// How a tool call came to be allowed to run.
///
/// This is the fact the transcript must not lose. A result row on its own says
/// the work happened; it does not say whether anyone agreed to it. Without
/// this, a reader at the quietest density sees a command ran and cannot tell
/// it apart from one that ran unasked, which is the ambiguity the approval row
/// existed to remove.
///
/// The absence of a value is meaningful and is not "unknown": it means no
/// standing rule and no card were involved, which is the ordinary case for a
/// tool that never needed permission.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolAuthorization {
    /// A person was shown an approval card for this call and allowed it.
    AskedAndApproved,
    /// A standing rule the person set earlier allowed it without asking.
    StandingRule,
}

/// One tracked tool call. A light projection of the TS `ToolCallInfo`.
#[derive(Clone, Debug)]
pub struct ToolCallEntry {
    /// Stable, unique row identity assigned by the timeline at first sighting.
    /// Unlike [`Self::id`], this NEVER collides: harn restarts tool-call ids per
    /// turn (`tc_1`, `tc_3`, ...), so two rows in a session can share an `id`.
    /// Post-turn addressing (`/expand`, `/peek`, `/restore`) keys on this so a
    /// resolved row is never confused with a same-`id` row from another turn.
    pub row_key: u64,
    /// Canonical tool-call id from harn. Not unique across turns; use
    /// [`Self::row_key`] to address a specific row.
    pub id: String,
    /// Tool name (`read`, `edit`, `run`, ...).
    pub name: String,
    /// Lifecycle status.
    pub status: ToolStatus,
    /// Compact input summary (usually a path/query), or `None` until args arrive.
    pub input_preview: Option<String>,
    /// The model's stated purpose for this call, when supplied.
    pub purpose: Option<String>,
    /// Compact output/result preview, or `None` until a terminal update.
    /// May span multiple lines for tool-result previews (burin#5349); the
    /// transcript renderer owns laying those out as separate visual rows.
    pub output_preview: Option<String>,
    /// Displayable result lines measured before preview truncation or eviction.
    pub output_line_count: Option<usize>,
    /// Retained detail, usually a bounded unified diff or an opaque recorded
    /// result kept for inspection in expanded transcript cards.
    pub detail_preview: Option<String>,
    /// True when the output preview was dropped by the resident result cache.
    pub output_preview_evicted: bool,
    /// True when the detail preview was dropped by the resident result cache.
    pub detail_preview_evicted: bool,
    /// Optional on-disk full result when the raw tool output is too large to
    /// keep readable inline.
    pub output_spool: Option<ToolResultSpool>,
    /// User-pinned expanded row state, set by interactive `/expand`.
    pub expanded: bool,
    /// User-pinned peeked-diff state, set by interactive `/peek`. Renders the
    /// full unified diff inline (vs the bounded verbose preview) and persists
    /// across re-renders until `/peek none` collapses it.
    pub peeked: bool,
    /// How this call came to be allowed to run, when anything allowed it.
    /// Rendered on the row itself at every density, so dropping the separate
    /// approval row never drops the fact that someone agreed.
    pub authorization: Option<ToolAuthorization>,
    /// Wall-clock instant the call first entered the `Running` state, when
    /// observed. Paired with [`Self::finished_at`] to derive the per-action
    /// duration shown as a dimmed suffix on the completed row (Codex `exec_cell`
    /// pattern).
    pub started_at: Option<SystemTime>,
    /// Wall-clock instant the call reached a terminal status, when observed.
    pub finished_at: Option<SystemTime>,
    /// Total time the call spent parked on an approval card while its action
    /// clock was running. Harn announces a call (`tool_call` pending, then
    /// `in_progress`) BEFORE it asks `session/request_permission`, so a user
    /// who takes 94s to answer the card would otherwise read as a 94s command.
    /// [`Self::duration`] subtracts this so the row times the action, not the
    /// human.
    pub approval_wait: Duration,
    /// Instant the currently open approval card was raised for this call, or
    /// `None` when no card is pending. Closed into [`Self::approval_wait`] when
    /// the card is answered.
    pub approval_wait_started_at: Option<SystemTime>,
}

impl ToolCallEntry {
    /// Construct an entry with the given row identity/id/name/status and no
    /// previews. `row_key` is the timeline-assigned stable identity (see
    /// [`Self::row_key`]); `id` is harn's per-turn tool-call id.
    pub fn new(
        row_key: u64,
        id: impl Into<String>,
        name: impl Into<String>,
        status: ToolStatus,
    ) -> Self {
        Self {
            row_key,
            id: id.into(),
            name: name.into(),
            status,
            input_preview: None,
            purpose: None,
            output_preview: None,
            output_line_count: None,
            detail_preview: None,
            output_preview_evicted: false,
            detail_preview_evicted: false,
            output_spool: None,
            expanded: false,
            peeked: false,
            authorization: None,
            started_at: None,
            finished_at: None,
            approval_wait: Duration::ZERO,
            approval_wait_started_at: None,
        }
    }

    /// The time the call spent acting once both endpoints are known and the
    /// finish is not before the start: wall-clock span minus any approval wait
    /// that overlapped the action clock (saturating at zero). `None` while in
    /// flight or when timing was not captured. A non-monotonic clock
    /// (finish < start) yields `None` rather than a bogus negative span.
    pub fn duration(&self) -> Option<Duration> {
        let (started, finished) = (self.started_at?, self.finished_at?);
        let wall = finished.duration_since(started).ok()?;
        Some(wall.saturating_sub(self.approval_wait))
    }

    /// Open an approval wait at `at`. A second card while one is already open
    /// keeps the first stamp so the wait is never under-counted.
    pub(crate) fn begin_approval_wait_at(&mut self, at: SystemTime) {
        self.approval_wait_started_at.get_or_insert(at);
    }

    /// Close the open approval wait at `at`, folding into
    /// [`Self::approval_wait`] only the part that overlapped the action clock.
    /// A wait that ended before the clock started (or while no clock was
    /// running) cannot have inflated the duration, so it contributes nothing.
    /// Returns the amount folded in; `Duration::ZERO` when no wait was open.
    pub(crate) fn end_approval_wait_at(&mut self, at: SystemTime) -> Duration {
        let Some(raised_at) = self.approval_wait_started_at.take() else {
            return Duration::ZERO;
        };
        let Some(started) = self.started_at else {
            return Duration::ZERO;
        };
        let overlap_from = raised_at.max(started);
        let overlap = at.duration_since(overlap_from).unwrap_or(Duration::ZERO);
        self.approval_wait += overlap;
        overlap
    }
}

/// Metadata for a full tool result written outside the inline transcript.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolResultSpool {
    /// Project-relative path shown in the transcript, e.g.
    /// `.burin/tool-results/t1.txt`.
    pub path: String,
    /// Raw byte length of the spooled payload.
    pub byte_len: usize,
    /// Line count of the spooled payload.
    pub line_count: usize,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tool_status_label_is_the_canonical_lifecycle_vocabulary() {
        assert_eq!(ToolStatus::Pending.label(), "pending");
        assert_eq!(ToolStatus::Running.label(), "running");
        assert_eq!(ToolStatus::Ok.label(), "completed");
        assert_eq!(ToolStatus::Error.label(), "failed");
        assert_eq!(ToolStatus::ParseAborted.label(), "parse_aborted");
    }

    fn running_entry(started_at: SystemTime) -> ToolCallEntry {
        let mut entry = ToolCallEntry::new(1, "tc_1", "run", ToolStatus::Running);
        entry.started_at = Some(started_at);
        entry
    }

    #[test]
    fn duration_excludes_an_approval_wait_inside_the_action_clock() {
        // Falsifier for dogfood #7: a 5s approval wait on a call that itself
        // took well under a second must not read as a 5s command.
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = running_entry(t0);
        entry.begin_approval_wait_at(t0 + Duration::from_millis(100));
        let folded = entry.end_approval_wait_at(t0 + Duration::from_millis(5_100));
        assert_eq!(folded, Duration::from_secs(5));
        entry.finished_at = Some(t0 + Duration::from_millis(5_400));

        // Every timestamp here is a fixed constant, so the shown duration is
        // exact arithmetic rather than a measurement. Assert the exact value:
        // a `< 1s` bound beside it adds nothing, and reads to the wall-clock
        // gate as a verdict decided on a measured duration.
        let shown = entry.duration().expect("both endpoints known");
        assert_eq!(shown, Duration::from_millis(400), "showed {shown:?}");
    }

    #[test]
    fn approval_wait_before_the_action_clock_starts_is_not_subtracted() {
        // Card raised while the row is still Pending (no `Running` observed yet):
        // the clock only starts after the answer, so nothing overlaps.
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = ToolCallEntry::new(1, "tc_1", "run", ToolStatus::Pending);
        entry.begin_approval_wait_at(t0);
        assert_eq!(
            entry.end_approval_wait_at(t0 + Duration::from_secs(5)),
            Duration::ZERO
        );
        entry.started_at = Some(t0 + Duration::from_secs(5));
        entry.finished_at = Some(t0 + Duration::from_secs(7));
        assert_eq!(entry.duration(), Some(Duration::from_secs(2)));
    }

    #[test]
    fn approval_wait_straddling_the_clock_start_counts_only_the_overlap() {
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = ToolCallEntry::new(1, "tc_1", "run", ToolStatus::Pending);
        entry.begin_approval_wait_at(t0);
        entry.started_at = Some(t0 + Duration::from_secs(3));
        assert_eq!(
            entry.end_approval_wait_at(t0 + Duration::from_secs(5)),
            Duration::from_secs(2)
        );
    }

    #[test]
    fn approval_wait_never_drives_the_duration_negative() {
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = running_entry(t0);
        entry.approval_wait = Duration::from_secs(10);
        entry.finished_at = Some(t0 + Duration::from_secs(4));
        assert_eq!(entry.duration(), Some(Duration::ZERO));
    }

    #[test]
    fn ending_a_wait_that_was_never_opened_is_a_no_op() {
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = running_entry(t0);
        assert_eq!(
            entry.end_approval_wait_at(t0 + Duration::from_secs(9)),
            Duration::ZERO
        );
        assert_eq!(entry.approval_wait, Duration::ZERO);
    }

    #[test]
    fn a_second_card_while_one_is_open_keeps_the_earlier_stamp() {
        let t0 = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        let mut entry = running_entry(t0);
        entry.begin_approval_wait_at(t0 + Duration::from_secs(1));
        entry.begin_approval_wait_at(t0 + Duration::from_secs(3));
        assert_eq!(
            entry.end_approval_wait_at(t0 + Duration::from_secs(5)),
            Duration::from_secs(4)
        );
    }

    #[test]
    fn tool_status_terminal_states_carry_terminal_labels() {
        // Every terminal status has a label, so a persisted record can never show
        // a live status for a finished call.
        for status in [
            ToolStatus::Ok,
            ToolStatus::Error,
            ToolStatus::ParseAborted,
            ToolStatus::Interrupted,
        ] {
            assert!(status.is_terminal());
            assert!(!status.label().is_empty());
        }
    }
}
