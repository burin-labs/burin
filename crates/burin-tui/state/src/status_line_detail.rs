//! Status-line detail: how much of the persistent chrome to show.
//!
//! The transcript has [`TranscriptDensity`](crate::TranscriptDensity); the
//! header and hint bar had nothing. Every chip either shipped or did not, so a
//! person who found the screen busy could quieten what already happened and
//! nothing about the frame around it (bc#8751).
//!
//! This enum is that missing control, and it is deliberately the smallest one
//! that answers the ask: the shipped status line, or a simplified one. Which
//! chips a level keeps is not decided here — it is one priority floor applied
//! to the status line's own drop ladder, so the level cannot disagree with the
//! order a narrow terminal already drops chips in. The floor lives beside the
//! ladder in `burin_tui_render::status_line`; this crate owns the vocabulary
//! and the persisted spelling.

/// How much of the status line to render.
///
/// Ordered quietest to loudest, like [`TranscriptDensity`](crate::TranscriptDensity),
/// so a third level would be additive rather than a rewrite.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum StatusLineDetail {
    /// Keep what the session is doing; drop how it is configured and which
    /// build it is. Identity, mode, model, live state and live telemetry stay;
    /// the theme name, the build version, the loaded-skill count, and the
    /// density key hint go.
    Simplified,
    /// Every chip. The shipped status line.
    #[default]
    Standard,
}

impl StatusLineDetail {
    /// Every level, quietest first. The order the UI presents them in.
    pub const ALL: [StatusLineDetail; 2] =
        [StatusLineDetail::Simplified, StatusLineDetail::Standard];

    /// The persisted/config spelling. This is the wire form of
    /// `tui.statusLine` in `~/.burin/config.json` and must not change without
    /// a migration.
    pub fn as_str(self) -> &'static str {
        match self {
            StatusLineDetail::Simplified => "simplified",
            StatusLineDetail::Standard => "standard",
        }
    }

    /// The label shown to a person, kept separate from [`Self::as_str`] so the
    /// persisted and displayed vocabularies can move independently.
    pub fn label(self) -> &'static str {
        match self {
            StatusLineDetail::Simplified => "Simplified",
            StatusLineDetail::Standard => "Standard",
        }
    }

    /// Parse the persisted spelling. Case- and space-insensitive so a
    /// hand-edited config file is not punished for `"Simplified"`.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "simplified" => Some(StatusLineDetail::Simplified),
            "standard" => Some(StatusLineDetail::Standard),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_is_standard_so_the_shipped_chrome_does_not_move() {
        assert_eq!(StatusLineDetail::default(), StatusLineDetail::Standard);
    }

    #[test]
    fn parse_round_trips_every_level() {
        for level in StatusLineDetail::ALL {
            assert_eq!(StatusLineDetail::parse(level.as_str()), Some(level));
        }
        assert_eq!(
            StatusLineDetail::parse("  SIMPLIFIED "),
            Some(StatusLineDetail::Simplified)
        );
        assert_eq!(StatusLineDetail::parse("minimal"), None);
    }

    #[test]
    fn simplified_sorts_below_standard_so_a_third_level_is_additive() {
        assert!(StatusLineDetail::Simplified < StatusLineDetail::Standard);
    }
}
