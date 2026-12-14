//! Long-running-session heartbeat HUD chip (burin#1284, epic #1284 domain 8/11
//! "confidence for 20+ minute autonomous sessions").
//!
//! ## The gap this closes
//!
//! The header already shows `Working ⠙ 2:34 · edit` — an animated spinner, the
//! turn's total elapsed, and the current phase. But during a long autonomous
//! run that is *not enough* to tell a quietly-working session from a hung one:
//! the spinner keeps spinning and `elapsed` keeps climbing identically whether
//! the agent is making steady progress or wedged on a stuck tool call. The
//! operator is left guessing.
//!
//! This module owns the missing liveness signal: the **age of the last
//! observable activity** (a streamed chunk, a tool call, a phase change, or a
//! usage-totals update — see
//! [`RuntimeStore::running_header`](burin_tui_state::RuntimeStore::running_header)),
//! classified once by [`turn_liveness`] into [`TurnLiveness`]. While activity is
//! recent nothing extra is shown; once the run goes quiet past a threshold the
//! header's one spinner takes the warning/danger color and a static
//! `nothing new for Ns` hint names the age, so a silent-but-working run is
//! visibly distinguished from a hung one at the point of supervision without a
//! second animation competing with the first.
//!
//! Pure render, mirroring the [`spend_hud_spans`](crate::spend::spend_hud_spans) pattern:
//! every input is passed in, no state, no I/O. The chip renders nothing unless a
//! run is active — it is unobtrusive off-turn. No agent behavior changes; this
//! is purely a render/UX affordance over state the client already mirrors.

use std::time::Duration;

use ratatui::style::{Modifier, Style};
use ratatui::text::Span;

use burin_tui_state::RunningHeader;

use crate::RenderConfig;

/// Quiet age past which the heartbeat flips from a calm pulse to a "going quiet"
/// caution color. Below this, a brief lull between tool calls / streamed chunks
/// is normal and should not raise an alarm.
const QUIET_WARN_SECS: u64 = 20;
/// Quiet age past which the heartbeat escalates to a "looks stalled" danger
/// color — long enough that a healthy run would almost always have emitted
/// *something* (a chunk, a tool boundary, a usage update).
const QUIET_STALL_SECS: u64 = 90;
/// Minimum gap between `elapsed` and the quiet age for the two to count as
/// *distinct* counters. Below this the quiet age still spans essentially the
/// whole turn (no observable output yet), so surfacing it would just duplicate
/// the header's `Working M:SS` timer; see [`heartbeat_hud_spans`].
const DEDUPE_ACTIVITY_GAP: Duration = Duration::from_secs(2);

/// The one liveness state of an in-flight turn. Every surface that colors,
/// animates, or annotates "the turn is running" reads this, so the header
/// spinner and the quiet-age hint cannot disagree about whether the run is
/// healthy (dogfood 2026-09-01 item 5: the top bar showed a calm `Working…`
/// spinner and a pulsing `nothing new for 30s` chip at once, two animations
/// telling two stories about one fact).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnLiveness {
    /// Recently active, or quiet but indistinguishable from the elapsed timer.
    Active,
    /// Produced output, then fell silent for at least [`QUIET_WARN_SECS`].
    Quiet(Duration),
    /// Silent for at least [`QUIET_STALL_SECS`], however it got there.
    Stalled(Duration),
}

/// Classify an in-flight turn. `None` (no active turn) reads as
/// [`TurnLiveness::Active`] so an idle surface never shows a stale warning.
///
/// - recently active → `Active`; the header's `Working` label already says so.
/// - no output *yet* (quiet age still spans essentially the whole turn) →
///   `Active` below the stall line: the header's `Working M:SS` timer is already
///   that exact climbing counter, so a second `nothing new for Ns` would be a
///   redundant, needlessly-alarming duplicate.
/// - genuinely gone quiet (produced output, then fell silent, so quiet age is
///   meaningfully younger than elapsed) and quiet ≥ [`QUIET_WARN_SECS`] →
///   `Quiet` — a distinct, informative signal, not a copy of the elapsed timer.
/// - quiet ≥ [`QUIET_STALL_SECS`] → `Stalled`. This fires even from a wedged
///   first tool call (no output from the start): a 90s+ silence is a real stall
///   regardless of how it arose.
pub fn turn_liveness(running: Option<&RunningHeader>) -> TurnLiveness {
    let Some(running) = running else {
        return TurnLiveness::Active;
    };
    let quiet = running.since_activity.unwrap_or(Duration::ZERO);
    let quiet_secs = quiet.as_secs();
    if quiet_secs >= QUIET_STALL_SECS {
        return TurnLiveness::Stalled(quiet);
    }
    if quiet_secs < QUIET_WARN_SECS {
        return TurnLiveness::Active;
    }
    // `since_activity` is seeded to the turn's start instant, so until the first
    // observable activity lands it climbs in lockstep with `elapsed`.
    let active_before_quiet = running.elapsed.saturating_sub(quiet) >= DEDUPE_ACTIVITY_GAP;
    if active_before_quiet {
        TurnLiveness::Quiet(quiet)
    } else {
        TurnLiveness::Active
    }
}

impl TurnLiveness {
    /// The color the running-turn spinner wears in this state. The spinner is
    /// the single animated element; its color is how the stall escalation
    /// reaches the eye without a second animation.
    pub fn spinner_style(self, config: &RenderConfig) -> Style {
        match self {
            TurnLiveness::Active | TurnLiveness::Quiet(_) => {
                Style::default().fg(config.palette.warning)
            }
            TurnLiveness::Stalled(_) => Style::default()
                .fg(config.palette.danger)
                .add_modifier(Modifier::BOLD),
        }
    }
}

/// Build the long-running quiet-age hint (burin#1284).
///
/// Renders nothing while the turn reads as [`TurnLiveness::Active`] (or when no
/// turn is running). Otherwise it names the age since the last observable
/// activity: `nothing new for 24s` in the warning lane, `nothing new for 2:10`
/// bold in the danger lane once stalled. The hint is static text: the header's
/// `Working` spinner is the one animation, and it takes the same liveness color
/// via [`TurnLiveness::spinner_style`], so staleness is read, not watched.
pub fn heartbeat_hud_spans(
    running: Option<&RunningHeader>,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    let liveness = turn_liveness(running);
    let quiet = match liveness {
        TurnLiveness::Active => return Vec::new(),
        TurnLiveness::Quiet(quiet) | TurnLiveness::Stalled(quiet) => quiet,
    };
    // No leading separator or outer padding — the status line owns the
    // separation between this chip and its neighbours.
    vec![Span::styled(
        burin_tui_util::localized_format!("nothing new for {}", format_quiet(quiet)),
        liveness.spinner_style(config),
    )]
}

/// Format a quiet age compactly: `24s` under a minute, `2:10` at or above one.
pub(crate) fn format_quiet(quiet: Duration) -> String {
    let total = quiet.as_secs();
    if total < 60 {
        format!("{total}s")
    } else {
        let minutes = total / 60;
        let seconds = total % 60;
        format!("{minutes}:{seconds:02}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::config;

    fn spans_text(spans: &[Span<'static>]) -> String {
        spans.iter().map(|s| s.content.as_ref()).collect()
    }

    fn header(since_activity: Option<Duration>) -> RunningHeader {
        RunningHeader {
            elapsed: Duration::from_secs(120),
            phase: Some("edit".to_string()),
            since_activity,
        }
    }

    fn header_with(elapsed: Duration, since_activity: Option<Duration>) -> RunningHeader {
        RunningHeader {
            elapsed,
            phase: Some("edit".to_string()),
            since_activity,
        }
    }

    #[test]
    fn hidden_when_no_active_run() {
        assert!(heartbeat_hud_spans(None, &config()).is_empty());
    }

    #[test]
    fn recent_activity_is_hidden_to_avoid_duplicate_working_status() {
        let config = config();
        let spans = heartbeat_hud_spans(Some(&header(Some(Duration::from_secs(3)))), &config);
        assert!(spans.is_empty());
    }

    #[test]
    fn going_quiet_surfaces_age_in_warning_lane() {
        let config = config();
        let spans = heartbeat_hud_spans(Some(&header(Some(Duration::from_secs(24)))), &config);
        let text = spans_text(&spans);
        assert!(
            text.contains("nothing new for 24s"),
            "quiet age shown: {text}"
        );
        assert_eq!(spans[0].style.fg, Some(config.palette.warning));
    }

    #[test]
    fn long_silence_escalates_to_bold_danger() {
        let config = config();
        let spans = heartbeat_hud_spans(Some(&header(Some(Duration::from_secs(130)))), &config);
        let text = spans_text(&spans);
        assert!(
            text.contains("nothing new for 2:10"),
            "minutes formatting: {text}"
        );
        assert_eq!(spans[0].style.fg, Some(config.palette.danger));
        assert!(spans[0].style.add_modifier.contains(Modifier::BOLD));
    }

    #[test]
    fn missing_activity_instant_reads_as_freshly_active() {
        // Before the first activity lands, `since_activity` is `None`; the chip
        // treats that as age-zero (freshly active), never a false stall.
        let config = config();
        let spans = heartbeat_hud_spans(Some(&header(None)), &config);
        let text = spans_text(&spans);
        assert!(spans.is_empty(), "no duplicate working chip: {text}");
    }

    #[test]
    fn no_output_yet_is_deduped_to_a_single_working_counter() {
        // A fresh turn that has produced nothing yet: the quiet age tracks
        // `elapsed` exactly (both seeded from the turn start). Past the warn
        // line the chip would just duplicate the header's `Working M:SS` timer
        // in the same warning color, so it stays hidden.
        let config = config();
        let quiet = Duration::from_secs(45);
        let spans = heartbeat_hud_spans(Some(&header_with(quiet, Some(quiet))), &config);
        assert!(
            spans.is_empty(),
            "quiet≈elapsed must not add a second identical counter: {}",
            spans_text(&spans)
        );
    }

    #[test]
    fn gone_quiet_after_real_activity_still_shows_the_distinct_chip() {
        // Produced output for a while (elapsed 5:00) then fell silent 45s ago:
        // the quiet age is meaningfully younger than elapsed, so it is a real,
        // distinct signal and is surfaced.
        let config = config();
        let spans = heartbeat_hud_spans(
            Some(&header_with(
                Duration::from_secs(300),
                Some(Duration::from_secs(45)),
            )),
            &config,
        );
        let text = spans_text(&spans);
        assert!(
            text.contains("nothing new for 45s"),
            "distinct quiet age shown: {text}"
        );
        assert_eq!(spans[0].style.fg, Some(config.palette.warning));
    }

    #[test]
    fn stall_from_the_start_still_escalates_even_without_prior_output() {
        // A wedged first tool call: no output from the start, so quiet == elapsed,
        // but a 95s silence is a genuine stall — the danger escalation must fire.
        let config = config();
        let quiet = Duration::from_secs(95);
        let spans = heartbeat_hud_spans(Some(&header_with(quiet, Some(quiet))), &config);
        let text = spans_text(&spans);
        assert!(
            text.contains("nothing new for 1:35"),
            "stall age shown: {text}"
        );
        assert_eq!(spans[0].style.fg, Some(config.palette.danger));
        assert!(spans[0].style.add_modifier.contains(Modifier::BOLD));
    }

    #[test]
    fn thresholds_are_inclusive_at_their_boundaries() {
        let config = config();
        // Exactly at the warn boundary → warning lane.
        let warn = heartbeat_hud_spans(
            Some(&header(Some(Duration::from_secs(QUIET_WARN_SECS)))),
            &config,
        );
        assert_eq!(warn[0].style.fg, Some(config.palette.warning));
        // One below → hidden.
        let calm = heartbeat_hud_spans(
            Some(&header(Some(Duration::from_secs(QUIET_WARN_SECS - 1)))),
            &config,
        );
        assert!(calm.is_empty());
        // Exactly at the stall boundary → danger lane.
        let stall = heartbeat_hud_spans(
            Some(&header(Some(Duration::from_secs(QUIET_STALL_SECS)))),
            &config,
        );
        assert_eq!(stall[0].style.fg, Some(config.palette.danger));
    }

    #[test]
    fn the_quiet_hint_is_static_text_with_no_spinner_glyph() {
        // Dogfood #5 falsifier: the hint must not carry an animated glyph. The
        // header's Working spinner is the one animation; render the hint under
        // the animated (emoji) glyph set and confirm no braille frame leaks in.
        let config = RenderConfig::resolve(false, "dark", burin_tui_state::AgentMode::Agent, false);
        let text = spans_text(&heartbeat_hud_spans(
            Some(&header(Some(Duration::from_secs(24)))),
            &config,
        ));
        assert_eq!(text, "nothing new for 24s");
        for frame in 0..16 {
            let glyph = config.spinner_glyph(frame);
            assert!(
                !text.contains(glyph),
                "hint {text:?} must not contain spinner frame {glyph:?}"
            );
        }
    }

    #[test]
    fn liveness_is_one_state_machine_behind_the_hint_and_the_spinner_color() {
        let config = config();
        // Idle / recently active / no-output-yet all read Active; the spinner
        // wears its ordinary color and no hint is shown.
        for running in [
            None,
            Some(header(Some(Duration::from_secs(3)))),
            Some(header(None)),
            Some(header_with(
                Duration::from_secs(45),
                Some(Duration::from_secs(45)),
            )),
        ] {
            assert_eq!(turn_liveness(running.as_ref()), TurnLiveness::Active);
            assert!(heartbeat_hud_spans(running.as_ref(), &config).is_empty());
        }
        // Quiet after output: warning color on both the hint and the spinner.
        let quiet = header_with(Duration::from_secs(300), Some(Duration::from_secs(45)));
        let liveness = turn_liveness(Some(&quiet));
        assert_eq!(liveness, TurnLiveness::Quiet(Duration::from_secs(45)));
        assert_eq!(
            liveness.spinner_style(&config),
            heartbeat_hud_spans(Some(&quiet), &config)[0].style
        );
        assert_eq!(
            liveness.spinner_style(&config).fg,
            Some(config.palette.warning)
        );
        // Stalled: danger + bold on both, even with no prior output.
        let stalled = header_with(Duration::from_secs(95), Some(Duration::from_secs(95)));
        let liveness = turn_liveness(Some(&stalled));
        assert_eq!(liveness, TurnLiveness::Stalled(Duration::from_secs(95)));
        let style = liveness.spinner_style(&config);
        assert_eq!(style.fg, Some(config.palette.danger));
        assert!(style.add_modifier.contains(Modifier::BOLD));
        assert_eq!(style, heartbeat_hud_spans(Some(&stalled), &config)[0].style);
    }

    #[test]
    fn format_quiet_scales_seconds_to_minutes() {
        assert_eq!(format_quiet(Duration::from_secs(5)), "5s");
        assert_eq!(format_quiet(Duration::from_secs(59)), "59s");
        assert_eq!(format_quiet(Duration::from_secs(60)), "1:00");
        assert_eq!(format_quiet(Duration::from_secs(130)), "2:10");
    }

    #[test]
    fn snapshot_quiet_heartbeat_renders_into_a_grid() {
        use burin_tui_util::test_backend::terminal;
        use ratatui::text::Line;
        use ratatui::widgets::Paragraph;

        // A run that has been quiet for 24s: the warning-lane chip with its age.
        let spans = heartbeat_hud_spans(Some(&header(Some(Duration::from_secs(24)))), &config());
        let mut terminal = terminal(32, 1);
        terminal
            .draw(|f| f.render_widget(Paragraph::new(Line::from(spans)), f.area()))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }
}
