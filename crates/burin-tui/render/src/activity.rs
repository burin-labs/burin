//! The in-flight turn label shared by the transcript and the status bar.
//!
//! While a turn runs the user needs one fact — *something is happening, and
//! this is what* — in the place they are already looking. That place is the
//! transcript, directly under their own message; the status bar is a compact
//! mirror of the same fact (bc#6313).
//!
//! Both surfaces build their label here so they cannot drift into two
//! vocabularies for one state. Wording stays plain product language: the
//! running activity is named as the user would name it, not as a protocol
//! frame.

use std::time::Duration;

use burin_tui_state::RunningHeader;

use crate::RenderConfig;

/// The facts a surface needs to describe an in-flight turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnActivity<'a> {
    /// How long the turn has been running.
    pub elapsed: Duration,
    /// Time since the most recent observable activity, when known.
    pub since_activity: Option<Duration>,
    /// What is happening right now (for example the running tool), when known.
    pub detail: Option<&'a str>,
}

/// `⣟ Working… · Running a command` — spinner and current activity. The
/// turn clock is the header's, so a screen shows one clock, not two. The detail arrives already in product words: the phase is
/// normalized at `RuntimeStore`, the one owner of that shape. The spinner glyph and whether it animates are the config's call,
/// so screen-reader mode gets the flat `Working…` form for free.
pub fn activity_label(
    activity: &TurnActivity<'_>,
    config: &RenderConfig,
    spinner_frame: usize,
) -> String {
    let mut label = config.spinner_label(
        burin_tui_util::localization::translate("Working"),
        spinner_frame,
    );
    if let Some(detail) = activity.detail.map(str::trim).filter(|d| !d.is_empty()) {
        label.push_str(", ");
        label.push_str(detail);
    }
    let header = RunningHeader {
        elapsed: activity.elapsed,
        phase: None,
        since_activity: activity.since_activity,
    };
    if let crate::heartbeat::TurnLiveness::Quiet(quiet)
    | crate::heartbeat::TurnLiveness::Stalled(quiet) =
        crate::heartbeat::turn_liveness(Some(&header))
    {
        label.push_str(", ");
        label.push_str(&burin_tui_util::localized_format!(
            "No updates for {}",
            crate::heartbeat::format_quiet(quiet)
        ));
    }
    label
}

/// `m:ss`, or `h:mm:ss` once a turn passes an hour.
pub fn format_elapsed(duration: Duration) -> String {
    let total = duration.as_secs();
    let seconds = total % 60;
    let minutes = (total / 60) % 60;
    let hours = total / 3600;
    if hours > 0 {
        format!("{hours}:{minutes:02}:{seconds:02}")
    } else {
        format!("{minutes}:{seconds:02}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_state::AgentMode;

    fn config() -> RenderConfig {
        RenderConfig::resolve(false, "dark", AgentMode::Agent, false)
    }

    #[test]
    fn elapsed_rolls_into_hours() {
        assert_eq!(format_elapsed(Duration::from_secs(0)), "0:00");
        assert_eq!(format_elapsed(Duration::from_secs(45)), "0:45");
        assert_eq!(format_elapsed(Duration::from_secs(605)), "10:05");
        assert_eq!(format_elapsed(Duration::from_secs(3_661)), "1:01:01");
    }

    #[test]
    fn label_carries_the_detail_but_not_the_clock() {
        let label = activity_label(
            &TurnActivity {
                elapsed: Duration::from_secs(45),
                since_activity: None,
                detail: Some("book_test_flight"),
            },
            &config(),
            0,
        );
        assert!(label.contains("Working"), "got {label}");
        assert!(
            !label.contains("0:45"),
            "the clock is the header's, got {label}"
        );
        assert!(label.contains("book_test_flight"), "got {label}");
    }

    #[test]
    fn blank_detail_is_omitted_rather_than_shown_as_an_empty_segment() {
        for detail in [None, Some(""), Some("   ")] {
            let label = activity_label(
                &TurnActivity {
                    elapsed: Duration::from_secs(5),
                    since_activity: None,
                    detail,
                },
                &config(),
                0,
            );
            assert!(
                !label.ends_with(','),
                "empty detail must not leave a dangling separator, got {label}"
            );
        }
    }
}
