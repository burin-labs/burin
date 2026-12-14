//! Transient UI overlay / focus / notice state — a light port of the TS
//! `tui/src/state/ui-state-store.ts`.
//!
//! The TS store is a grab-bag of overlay pickers (model/sessions/timeline/
//! subagents/channels), run-state hints, worker-task tracking, drain
//! decisions, a debug ring, the calm thought peek, and the composer draft.
//! Run-state, iteration, and pending-question hints move to
//! [`crate::runtime::RuntimeStore`] (they are agent-runtime concerns); the
//! per-store debug ring + worker/drain panes are out of scope. What remains
//! here is the pure-UI surface the task asks for: which overlay is active,
//! which pane holds soft focus, and the single transient notice line.
//!
//! Parity notes / deviations from the TS source:
//! - The TS store exposes a separate boolean / nullable field per overlay
//!   (`modelPicker`, `sessionsPicker`, `changelogOverlayOpen`,
//!   `showSessionOverview`, `transcriptSearchOpen`, `feedbackModalOpen`, …).
//!   Those are mutually exclusive in practice (only one full-screen overlay is
//!   ever mounted), so this port collapses them into a single [`Overlay`] enum
//!   — simpler and dumber while preserving the behavior the renderer needs.
//! - `focusedPane` -> [`FocusTarget`]; defaults to the prompt, matching the TS
//!   `focusedPane: "prompt"` default.
//! - `notice` -> [`UiStateStore::notice`]; `setNotice(null)` clears it.

use std::time::{Duration, Instant};

use crate::{StatusLineDetail, TranscriptDensity};

/// How long a [`NoticeKind::Transient`] confirmation lingers before it
/// auto-clears. Short enough that successive confirmations flash-and-vanish
/// instead of piling up in the status bar, long enough to actually be read.
pub const TRANSIENT_NOTICE_TTL: Duration = Duration::from_secs(4);

/// Whether a status-bar notice is an ephemeral confirmation or a durable
/// error/warning. The kind decides both styling and lifetime.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoticeKind {
    /// A confirmation ("Model set to …", "Copied", "/notify test sent"). It
    /// auto-clears on a short TTL *or* the next user input — whichever comes
    /// first — so a stream of confirmations never accumulates as faint text.
    Transient,
    /// An error, warning, or blocking state ("MCP auth error: …", "Blocked by
    /// safety floor: …"). It persists until replaced by another notice or the
    /// user dismisses it, exactly as every notice did before.
    Sticky,
}

/// A status-bar notice plus its lifetime policy. Sticky notices have no
/// `expires_at`; transient ones carry the [`Instant`] at which they lapse.
#[derive(Clone, Debug)]
pub struct StatusNotice {
    /// The text shown in the status bar. May carry embedded newlines.
    pub text: String,
    /// Confirmation vs. error/warning.
    pub kind: NoticeKind,
    /// When a transient notice should auto-clear, or `None` for sticky.
    pub expires_at: Option<Instant>,
    /// Timeline item carrying this same confirmation, when one was recorded.
    pub transcript_seq: Option<u64>,
}

impl StatusNotice {
    /// A transient confirmation that lapses [`TRANSIENT_NOTICE_TTL`] from now.
    pub fn transient(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            kind: NoticeKind::Transient,
            expires_at: Some(Instant::now() + TRANSIENT_NOTICE_TTL),
            transcript_seq: None,
        }
    }

    /// A sticky error/warning that persists until replaced or dismissed.
    pub fn sticky(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            kind: NoticeKind::Sticky,
            expires_at: None,
            transcript_seq: None,
        }
    }

    /// Associate a transient confirmation with its durable transcript item.
    pub fn with_transcript_seq(mut self, seq: Option<u64>) -> Self {
        self.transcript_seq = seq;
        self
    }

    /// True iff this notice carries a deadline that `now` has reached.
    pub fn is_expired_at(&self, now: Instant) -> bool {
        matches!(self.expires_at, Some(deadline) if now >= deadline)
    }
}

/// Which full-screen overlay / modal is currently mounted, if any. Collapses
/// the TS store's mutually-exclusive overlay flags into one active slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Overlay {
    /// No overlay — the transcript + composer are interactive.
    #[default]
    None,
    /// Model picker (`modelPicker`).
    ModelPicker,
    /// Sessions picker (`sessionsPicker`).
    SessionsPicker,
    /// MCP catalog picker (`/mcp`).
    McpPicker,
    /// Timeline graph view (`timelineGraph`, #853).
    Timeline,
    /// Full-screen changelog viewer (`changelogOverlayOpen`).
    Changelog,
    /// Live session stats.
    Stats,
    /// Session-overview pane (`showSessionOverview`).
    SessionOverview,
    /// Runtime diagnostics pane (`/debug`).
    Debug,
    /// Delegated subagents panel.
    Subagents,
    /// Harn channel receipts panel.
    Channels,
    /// Saved prompt templates panel.
    Prompts,
    /// Resolved skill catalog browser.
    SkillCatalog,
    /// Ctrl+F transcript search overlay (`transcriptSearchOpen`).
    TranscriptSearch,
    /// Ctrl+R prompt-history reverse-search overlay (#4051).
    PromptHistorySearch,
    /// Ctrl+K feedback-note modal (`feedbackModalOpen`).
    FeedbackModal,
    /// `/report`: compose a problem report for Burin support.
    SupportReport,
    /// Post-turn edit review pane (`/review`, #2218) backed by
    /// [`crate::review::ReviewStore`].
    Review,
    /// Revision-aware collaborative plan editor/preview/comment workspace.
    PlanWorkspace,
    /// First-run provider/model setup guidance.
    SetupGuide,
    /// Navigable, edit-in-place Settings overlay (`/settings`).
    Settings,
    /// Esc-Esc: choose an earlier message to rewind to.
    RewindPicker,
    /// Esc-Esc, second step: rewind the conversation, the code, or both.
    RewindScopePicker,
}

impl Overlay {
    /// `true` when an overlay is mounted (anything other than [`Overlay::None`]).
    pub fn is_open(self) -> bool {
        self != Overlay::None
    }
}

/// Which pane holds soft focus for mouse-driven affordances. Mirrors the TS
/// `FocusedPane` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum FocusTarget {
    /// The prompt composer (the TS default).
    #[default]
    Prompt,
    /// The scrollback transcript.
    Transcript,
}

/// Owned transient-UI state. Held by the app and mutated via `&mut`.
#[derive(Debug, Default, Clone)]
pub struct UiStateStore {
    overlay: Overlay,
    focus: FocusTarget,
    notice: Option<StatusNotice>,
    /// Whether the debug surface is enabled. Seeded from `BURIN_TUI_DEBUG=1`
    /// at startup (mirroring the Node TUI's `ui-state-store.ts`
    /// `debugEnabled: process.env["BURIN_TUI_DEBUG"] === "1"`), then toggled
    /// live. Session-scoped: preserved across [`UiStateStore::reset`].
    debug_enabled: bool,
    /// How much transcript detail to render. The single owner of a scale that
    /// used to be a verbose-tool-calls flag beside a turn-duration flag: both
    /// are now derived from it, so the two can never disagree. Session-scoped
    /// and preserved across [`UiStateStore::reset`]; the persisted default
    /// comes from `tui.transcriptDensity` in `~/.burin/config.json`.
    density: TranscriptDensity,
    /// How much of the header and hint bar to render. Session-scoped and
    /// preserved across [`UiStateStore::reset`]; the persisted default comes
    /// from `tui.statusLine` in `~/.burin/config.json`.
    status_line_detail: StatusLineDetail,
}

impl UiStateStore {
    /// Create the default UI state: no overlay, prompt-focused, no notice. The
    /// debug flag is seeded from `BURIN_TUI_DEBUG=1`, matching the Node TUI.
    pub fn new() -> Self {
        Self {
            debug_enabled: std::env::var("BURIN_TUI_DEBUG").as_deref() == Ok("1"),
            ..Self::default()
        }
    }

    /// The currently-mounted overlay.
    pub fn overlay(&self) -> Overlay {
        self.overlay
    }

    /// Mount (or replace) the active overlay. Pass [`Overlay::None`] to close.
    pub fn set_overlay(&mut self, overlay: Overlay) {
        self.overlay = overlay;
    }

    /// Close any mounted overlay (shorthand for `set_overlay(Overlay::None)`).
    pub fn close_overlay(&mut self) {
        self.overlay = Overlay::None;
    }

    /// The pane with soft focus.
    pub fn focus(&self) -> FocusTarget {
        self.focus
    }

    /// Move soft focus to `target`. Mirrors `setFocusedPane`.
    pub fn set_focus(&mut self, target: FocusTarget) {
        self.focus = target;
    }

    /// The current status-bar notice, if set.
    pub fn notice(&self) -> Option<&StatusNotice> {
        self.notice.as_ref()
    }

    /// Set (`Some`) or clear (`None`) the status-bar notice. Mirrors `setNotice`.
    pub fn set_notice(&mut self, notice: Option<StatusNotice>) {
        self.notice = notice;
    }

    /// Whether a transient (auto-clearing) notice is currently mounted. Drives
    /// the render loop's expiry timer so it only wakes while one is visible.
    pub fn has_active_transient_notice(&self) -> bool {
        matches!(
            self.notice.as_ref(),
            Some(notice) if notice.kind == NoticeKind::Transient
        )
    }

    /// Clear the notice iff it is transient and its deadline has passed at
    /// `now`. Returns whether anything was cleared (so the caller can re-render).
    /// Sticky notices are never affected.
    pub fn clear_expired_notice(&mut self, now: Instant) -> bool {
        if matches!(self.notice.as_ref(), Some(notice) if notice.is_expired_at(now)) {
            self.notice = None;
            return true;
        }
        false
    }

    /// Clear the notice iff it is transient, regardless of its deadline. Called
    /// on the next user input so a confirmation never lingers while the user is
    /// actively working. Returns whether anything was cleared. Sticky notices
    /// (errors/warnings) survive.
    pub fn clear_transient_notice(&mut self) -> bool {
        if self.has_active_transient_notice() {
            self.notice = None;
            return true;
        }
        false
    }

    /// Whether the debug surface is enabled (`BURIN_TUI_DEBUG=1` seed, or a live
    /// toggle). Mirrors the Node TUI's `debugEnabled` selector.
    pub fn debug_enabled(&self) -> bool {
        self.debug_enabled
    }

    /// Set the debug surface explicitly.
    pub fn set_debug_enabled(&mut self, enabled: bool) {
        self.debug_enabled = enabled;
    }

    /// Flip the debug surface on/off. Mirrors `toggleDebug`.
    pub fn toggle_debug(&mut self) {
        self.debug_enabled = !self.debug_enabled;
    }

    /// The active transcript density.
    pub fn density(&self) -> TranscriptDensity {
        self.density
    }

    /// Set the transcript density explicitly.
    pub fn set_density(&mut self, density: TranscriptDensity) {
        self.density = density;
    }

    /// The active status-line detail level.
    pub fn status_line_detail(&self) -> StatusLineDetail {
        self.status_line_detail
    }

    /// Set the status-line detail level explicitly.
    pub fn set_status_line_detail(&mut self, detail: StatusLineDetail) {
        self.status_line_detail = detail;
    }

    /// Advance to the next density. What the density key binding does.
    pub fn cycle_density(&mut self) -> TranscriptDensity {
        self.density = self.density.cycle();
        self.density
    }

    /// Whether tool calls render their verbose detail rows by default.
    /// Derived from [`Self::density`]; `/verbose` is an alias for the top of
    /// the scale.
    pub fn verbose_tool_calls(&self) -> bool {
        self.density.forces_tool_detail()
    }

    /// Set verbose tool-call rendering explicitly.
    ///
    /// `/verbose on` is the full density. `/verbose off` returns to the
    /// default rather than to whatever the reader had chosen before, because a
    /// boolean cannot express which of the two quieter levels they meant.
    pub fn set_verbose_tool_calls(&mut self, enabled: bool) {
        self.density = if enabled {
            TranscriptDensity::Full
        } else {
            TranscriptDensity::Standard
        };
    }

    /// Flip verbose tool-call rendering on/off.
    pub fn toggle_verbose_tool_calls(&mut self) {
        let enabled = self.verbose_tool_calls();
        self.set_verbose_tool_calls(!enabled);
    }

    /// Whether the assistant header shows the `· worked for 36s` turn-duration
    /// suffix. Derived from [`Self::density`]: every level but the quietest
    /// shows it.
    pub fn show_turn_duration(&self) -> bool {
        self.density.shows_turn_duration()
    }

    /// Reset to defaults (mirrors `resetUIStateStore`'s UI-surface reset). The
    /// `debug_enabled` flag and the transcript density are session-scoped and
    /// preserved, matching the Node store, which excludes `debugEnabled` from
    /// its reset.
    pub fn reset(&mut self) {
        let debug_enabled = self.debug_enabled;
        let density = self.density;
        let status_line_detail = self.status_line_detail;
        *self = Self::default();
        self.debug_enabled = debug_enabled;
        self.density = density;
        self.status_line_detail = status_line_detail;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_closed_prompt_focused_no_notice() {
        let store = UiStateStore::new();
        assert_eq!(store.overlay(), Overlay::None);
        assert!(!store.overlay().is_open());
        assert_eq!(store.focus(), FocusTarget::Prompt);
        assert!(store.notice().is_none());
    }

    #[test]
    fn overlay_open_and_close() {
        let mut store = UiStateStore::new();
        store.set_overlay(Overlay::ModelPicker);
        assert_eq!(store.overlay(), Overlay::ModelPicker);
        assert!(store.overlay().is_open());
        // Replacing one overlay with another keeps them mutually exclusive.
        store.set_overlay(Overlay::SessionsPicker);
        assert_eq!(store.overlay(), Overlay::SessionsPicker);
        store.close_overlay();
        assert_eq!(store.overlay(), Overlay::None);
    }

    #[test]
    fn focus_toggles() {
        let mut store = UiStateStore::new();
        store.set_focus(FocusTarget::Transcript);
        assert_eq!(store.focus(), FocusTarget::Transcript);
        store.set_focus(FocusTarget::Prompt);
        assert_eq!(store.focus(), FocusTarget::Prompt);
    }

    #[test]
    fn notice_set_and_clear() {
        let mut store = UiStateStore::new();
        store.set_notice(Some(StatusNotice::transient("saved")));
        assert_eq!(
            store.notice().map(|notice| notice.text.as_str()),
            Some("saved")
        );
        store.set_notice(None);
        assert!(store.notice().is_none());
    }

    #[test]
    fn expired_transient_notice_is_cleared() {
        let mut store = UiStateStore::new();
        // A transient notice whose deadline is already in the past.
        store.set_notice(Some(StatusNotice {
            text: "Model set to fast".into(),
            kind: NoticeKind::Transient,
            expires_at: Some(Instant::now() - Duration::from_secs(1)),
            transcript_seq: None,
        }));
        assert!(store.has_active_transient_notice());
        assert!(store.clear_expired_notice(Instant::now()));
        assert!(store.notice().is_none());
    }

    #[test]
    fn unexpired_transient_notice_survives_expiry_check() {
        let mut store = UiStateStore::new();
        store.set_notice(Some(StatusNotice::transient("Copied")));
        // TTL is seconds out; an immediate expiry check must not clear it.
        assert!(!store.clear_expired_notice(Instant::now()));
        assert!(store.notice().is_some());
    }

    #[test]
    fn sticky_notice_is_never_cleared_by_expiry() {
        let mut store = UiStateStore::new();
        store.set_notice(Some(StatusNotice::sticky("MCP auth error: nope")));
        assert!(!store.has_active_transient_notice());
        // Even far in the future, a sticky notice is not an expiry candidate.
        assert!(!store.clear_expired_notice(Instant::now() + Duration::from_secs(3600)));
        // And the on-input transient sweep leaves it alone too.
        assert!(!store.clear_transient_notice());
        assert_eq!(
            store.notice().map(|notice| notice.text.as_str()),
            Some("MCP auth error: nope")
        );
    }

    #[test]
    fn transient_notice_is_cleared_on_input_sweep() {
        let mut store = UiStateStore::new();
        store.set_notice(Some(StatusNotice::transient("Notifications enabled")));
        assert!(store.clear_transient_notice());
        assert!(store.notice().is_none());
    }

    #[test]
    fn reset_restores_defaults() {
        let mut store = UiStateStore::new();
        store.set_overlay(Overlay::Changelog);
        store.set_focus(FocusTarget::Transcript);
        store.set_notice(Some(StatusNotice::transient("x")));
        store.reset();
        assert_eq!(store.overlay(), Overlay::None);
        assert_eq!(store.focus(), FocusTarget::Prompt);
        assert!(store.notice().is_none());
    }

    #[test]
    fn debug_toggles_and_survives_reset() {
        // Default (no env seed in this constructed store path) is off; toggling
        // flips it, and reset preserves it (session-scoped, like the Node store).
        let mut store = UiStateStore::default();
        assert!(!store.debug_enabled());
        store.toggle_debug();
        assert!(store.debug_enabled());
        store.set_overlay(Overlay::Changelog);
        store.reset();
        assert_eq!(store.overlay(), Overlay::None);
        assert!(store.debug_enabled(), "debug flag is session-scoped");
    }

    #[test]
    fn verbose_tool_calls_toggle_and_survive_reset() {
        let mut store = UiStateStore::default();
        assert!(!store.verbose_tool_calls());
        store.toggle_verbose_tool_calls();
        assert!(store.verbose_tool_calls());
        store.set_overlay(Overlay::Changelog);
        store.reset();
        assert_eq!(store.overlay(), Overlay::None);
        assert!(
            store.verbose_tool_calls(),
            "verbose tool-call mode is session-scoped"
        );
    }

    #[test]
    fn turn_duration_follows_density_rather_than_its_own_flag() {
        // The suffix used to be an independent opt-out boolean. It is now
        // derived, so there is no state in which the two can disagree.
        let mut store = UiStateStore::new();
        assert_eq!(store.density(), TranscriptDensity::Standard);
        assert!(store.show_turn_duration(), "the default level shows it");

        store.set_density(TranscriptDensity::Minimal);
        assert!(!store.show_turn_duration());

        store.set_density(TranscriptDensity::Full);
        assert!(store.show_turn_duration());
    }

    #[test]
    fn density_cycles_and_survives_reset() {
        let mut store = UiStateStore::new();
        store.set_overlay(Overlay::Changelog);
        assert_eq!(store.cycle_density(), TranscriptDensity::Full);
        store.reset();
        assert_eq!(store.overlay(), Overlay::None);
        assert_eq!(
            store.density(),
            TranscriptDensity::Full,
            "density is session-scoped, like the debug flag"
        );
    }

    #[test]
    fn verbose_off_returns_to_the_default_level_not_to_minimal() {
        // A boolean cannot say which quieter level the reader meant, so `off`
        // lands on the documented default rather than guessing.
        let mut store = UiStateStore::new();
        store.set_density(TranscriptDensity::Minimal);
        store.set_verbose_tool_calls(true);
        assert_eq!(store.density(), TranscriptDensity::Full);
        store.set_verbose_tool_calls(false);
        assert_eq!(store.density(), TranscriptDensity::Standard);
    }
}
