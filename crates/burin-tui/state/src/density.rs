//! Transcript display density: how much of what already happened to show.
//!
//! One enum owns the whole scale. Before this existed the same question was
//! answered by three unrelated knobs — a session-scoped `/verbose` flag, a
//! separate turn-duration flag, and a fold rule hard-coded in one of the two
//! renderers — so a reader could not name their preference and the two
//! renderers could disagree about it.
//!
//! Density lives in the state crate rather than the render crate because the
//! transcript projection and the config reader both need it, and neither may
//! depend on the other's renderer.

/// How much transcript detail to render.
///
/// The variants are ordered quietest to loudest, and the ordering is load
/// bearing: [`Self::cycle`] walks it, and every visibility rule is written as
/// a comparison against a level rather than as a match over all three, so a
/// fourth level (wire events) is additive.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum TranscriptDensity {
    /// Read the agent's reasoning. Tool calls group by name, only actionable
    /// notices show, turn durations and judge detail are hidden.
    Minimal,
    /// Follow the work. The shipped default: read-only calls fold into one
    /// exploration row, everything else keeps its own row.
    #[default]
    Standard,
    /// Audit what happened. Every call renders verbose, nothing folds, and
    /// diagnostic notices are restored.
    Full,
}

impl TranscriptDensity {
    /// Every level, quietest first. The order the UI presents them in.
    pub const ALL: [TranscriptDensity; 3] = [
        TranscriptDensity::Minimal,
        TranscriptDensity::Standard,
        TranscriptDensity::Full,
    ];

    /// The persisted/config spelling. This is the wire form in
    /// `~/.burin/config.json` and must not change without a migration.
    pub fn as_str(self) -> &'static str {
        match self {
            TranscriptDensity::Minimal => "minimal",
            TranscriptDensity::Standard => "standard",
            TranscriptDensity::Full => "full",
        }
    }

    /// The label shown to a person. Distinct from [`Self::as_str`] so the
    /// persisted vocabulary and the display vocabulary can move independently.
    pub fn label(self) -> &'static str {
        match self {
            TranscriptDensity::Minimal => "Minimal",
            TranscriptDensity::Standard => "Standard",
            TranscriptDensity::Full => "Full",
        }
    }

    /// One line saying what this level does, for the settings row and `/density`.
    pub fn description(self) -> &'static str {
        match self {
            TranscriptDensity::Minimal => "prose and grouped tool calls only",
            TranscriptDensity::Standard => "the default: exploration folded, work shown",
            TranscriptDensity::Full => "every call verbose, nothing hidden",
        }
    }

    /// Parse the persisted spelling. Case- and space-insensitive so a
    /// hand-edited config file is not punished for `"Full"`.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "minimal" => Some(TranscriptDensity::Minimal),
            "standard" => Some(TranscriptDensity::Standard),
            "full" => Some(TranscriptDensity::Full),
            _ => None,
        }
    }

    /// The next level, wrapping from the loudest back to the quietest. What the
    /// density key binding does.
    pub fn cycle(self) -> Self {
        match self {
            TranscriptDensity::Minimal => TranscriptDensity::Standard,
            TranscriptDensity::Standard => TranscriptDensity::Full,
            TranscriptDensity::Full => TranscriptDensity::Minimal,
        }
    }

    /// True when every tool call renders its verbose input/output block
    /// regardless of the row's own pins. The successor to the standalone
    /// `verbose_tool_calls` render flag.
    pub fn forces_tool_detail(self) -> bool {
        self >= TranscriptDensity::Full
    }

    /// True when a completed assistant turn carries its ` · worked for 36s`
    /// suffix. The successor to the standalone `show_turn_duration` flag.
    pub fn shows_turn_duration(self) -> bool {
        self >= TranscriptDensity::Standard
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_is_standard_so_the_shipped_rendering_does_not_move() {
        assert_eq!(TranscriptDensity::default(), TranscriptDensity::Standard);
    }

    #[test]
    fn cycle_visits_every_level_and_returns() {
        let mut seen = vec![TranscriptDensity::Standard];
        let mut level = TranscriptDensity::Standard;
        for _ in 0..3 {
            level = level.cycle();
            seen.push(level);
        }
        assert_eq!(level, TranscriptDensity::Standard, "cycle must be closed");
        for candidate in TranscriptDensity::ALL {
            assert!(seen.contains(&candidate), "cycle skipped {candidate:?}");
        }
    }

    #[test]
    fn parse_round_trips_every_level() {
        for level in TranscriptDensity::ALL {
            assert_eq!(TranscriptDensity::parse(level.as_str()), Some(level));
        }
        assert_eq!(
            TranscriptDensity::parse("  FULL "),
            Some(TranscriptDensity::Full)
        );
        assert_eq!(TranscriptDensity::parse("verbose"), None);
    }

    #[test]
    fn only_full_forces_detail_and_only_minimal_hides_durations() {
        assert!(!TranscriptDensity::Minimal.forces_tool_detail());
        assert!(!TranscriptDensity::Standard.forces_tool_detail());
        assert!(TranscriptDensity::Full.forces_tool_detail());

        assert!(!TranscriptDensity::Minimal.shows_turn_duration());
        assert!(TranscriptDensity::Standard.shows_turn_duration());
        assert!(TranscriptDensity::Full.shows_turn_duration());
    }
}
