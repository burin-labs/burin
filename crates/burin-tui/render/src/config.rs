//! Render context.
//!
//! [`RenderConfig`] bundles the presentation policy the render path needs — the
//! [`GlyphSet`] (emoji vs ASCII) and the [`Palette`] (theme + mode colors), plus
//! the screen-reader (`accessible`) toggle — into one value threaded through the
//! render functions: one context, one source of truth, instead of separate
//! booleans and scattered color literals.
//!
//! The app resolves glyph mode, theme, active [`AgentMode`], and the effective
//! screen-reader flag before drawing each frame, then lends the resolved
//! [`RenderConfig`] immutably to the render layer. [`RenderConfig::default`] is
//! the emoji + dark-agent, non-accessible context so callers and tests can
//! render without wiring.
//!
//! **Accessible (screen-reader) mode** dominates glyph mode: when set, the app
//! draws the flat, linear [`render_linear`](crate::linear) transcript instead of
//! the 2D panel layout, and forces the ASCII glyph set + a static `Working…`
//! spinner (braille frames and decorative glyphs are noise — or unreadable — to
//! a screen reader). Auto-detection lives in [`accessibility`](crate::accessibility);
//! this struct just carries the resolved flag.

use burin_tui_state::{AgentMode, StatusLineDetail, TranscriptDensity};

use crate::glyphs::{resolve_glyph_mode, GlyphMode, GlyphSet};
use crate::termcaps::ColorProfile;
use crate::theme::{resolve_theme, Palette};

/// Frames of the braille spinner used in the non-accessible layout.
/// Accessible/ASCII mode never uses these — see [`RenderConfig::spinner_label`].
pub const BRAILLE_SPINNER_FRAMES: [&str; 10] = [
    "\u{280b}", // ⠋
    "\u{2819}", // ⠙
    "\u{2839}", // ⠹
    "\u{2838}", // ⠸
    "\u{283c}", // ⠼
    "\u{2834}", // ⠴
    "\u{2826}", // ⠦
    "\u{2827}", // ⠧
    "\u{2807}", // ⠇
    "\u{280f}", // ⠏
];

/// The static spinner glyph shown when the braille animation is suppressed
/// (ASCII / accessible mode).
pub const STATIC_SPINNER_GLYPH: &str = "\u{2026}"; // …

/// The render context: glyph dictionary + color palette + screen-reader toggle.
/// Cheap to copy (all fields are small `Copy` value types), so it is passed by
/// `&` on the hot path and cloned where an owned context is convenient.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct RenderConfig {
    /// The resolved glyph dictionary (emoji vs ASCII).
    pub glyphs: GlyphSet,
    /// The resolved color palette (theme + mode accent).
    pub palette: Palette,
    /// Negotiated terminal color depth. `Mono` also enables a non-hue diff
    /// emphasis channel so add/remove semantics do not rely on color alone.
    pub color_profile: ColorProfile,
    /// Screen-reader mode. When set, the app draws the linear transcript and
    /// glyphs/spinner resolve to their ASCII/static form. Auto-detected via
    /// [`accessibility::detect_screen_reader`](crate::accessibility::detect_screen_reader).
    pub accessible: bool,
    /// How much transcript detail to render. The single owner of the scale
    /// that used to be a `verbose_tool_calls` flag beside a `show_turn_duration`
    /// flag beside a fold rule hard-coded in this crate.
    pub density: TranscriptDensity,
    /// How much of the header and hint bar to render. The transcript's own
    /// scale is [`Self::density`]; this is the chrome's, and it resolves to a
    /// priority floor on the status line's drop ladder
    /// (`status_line::SIMPLIFIED_PRIORITY_FLOOR`).
    pub status_line_detail: StatusLineDetail,
}

impl RenderConfig {
    /// Build a context from explicit glyphs + palette (non-accessible).
    pub fn new(glyphs: GlyphSet, palette: Palette) -> Self {
        Self {
            glyphs,
            palette,
            color_profile: ColorProfile::TrueColor,
            accessible: false,
            density: TranscriptDensity::Standard,
            status_line_detail: StatusLineDetail::Standard,
        }
    }

    /// Resolve a context from the raw inputs the app holds: the explicit
    /// no-emoji flag, the theme-mode string (`auto` | `dark` | `light`), the
    /// active conversation [`AgentMode`], and the resolved screen-reader flag.
    /// Accessible mode forces the ASCII glyph set regardless of `no_emoji`.
    pub fn resolve(no_emoji: bool, theme_mode: &str, mode: AgentMode, accessible: bool) -> Self {
        Self::resolve_with_color_profile(
            no_emoji,
            theme_mode,
            mode,
            accessible,
            ColorProfile::TrueColor,
        )
    }

    /// Resolve the full render context against the terminal profile negotiated
    /// once at startup. Palette colors degrade here, before any renderer can
    /// accidentally bypass the terminal capability contract.
    pub fn resolve_with_color_profile(
        no_emoji: bool,
        theme_mode: &str,
        mode: AgentMode,
        accessible: bool,
        color_profile: ColorProfile,
    ) -> Self {
        let glyph_mode = if accessible {
            GlyphMode::Ascii
        } else {
            resolve_glyph_mode(no_emoji)
        };
        let glyphs = GlyphSet::new(glyph_mode);
        let palette =
            Palette::for_mode(resolve_theme(theme_mode), mode).for_color_profile(color_profile);
        Self {
            glyphs,
            palette,
            color_profile,
            accessible,
            density: TranscriptDensity::Standard,
            status_line_detail: StatusLineDetail::Standard,
        }
    }

    /// A context with the given [`GlyphSet`] and the default palette
    /// (non-accessible). Handy for the ASCII snapshot paths that only vary the
    /// glyph mode.
    pub fn with_glyphs(glyphs: GlyphSet) -> Self {
        Self {
            glyphs,
            palette: Palette::default(),
            color_profile: ColorProfile::TrueColor,
            accessible: false,
            density: TranscriptDensity::Standard,
            status_line_detail: StatusLineDetail::Standard,
        }
    }

    /// Return this context at the given transcript density.
    pub fn with_density(mut self, density: TranscriptDensity) -> Self {
        self.density = density;
        self
    }

    /// Return this context at the given status-line detail level.
    pub fn with_status_line_detail(mut self, detail: StatusLineDetail) -> Self {
        self.status_line_detail = detail;
        self
    }

    /// True when every tool call renders its verbose input/output block.
    /// Derived from [`Self::density`] so the answer has one owner.
    pub fn verbose_tool_calls(&self) -> bool {
        self.density.forces_tool_detail()
    }

    /// True when a completed assistant header carries its `· worked for 36s`
    /// suffix. Derived from [`Self::density`].
    pub fn show_turn_duration(&self) -> bool {
        self.density.shows_turn_duration()
    }

    /// Modifier that preserves add/remove distinction without hue. Normal
    /// color rendering stays visually unchanged; mono and screen-reader modes
    /// use bold additions and reverse-video removals alongside the `+`/`-`
    /// marker. Reverse video remains distinct even when structural diff already
    /// underlines an intra-line changed token.
    pub fn diff_line_emphasis(&self, marker: char) -> Option<ratatui::style::Modifier> {
        if !self.accessible && self.color_profile != ColorProfile::Mono {
            return None;
        }
        match marker {
            '+' => Some(ratatui::style::Modifier::BOLD),
            '-' => Some(ratatui::style::Modifier::REVERSED),
            _ => None,
        }
    }

    /// True iff the static (non-animated) spinner should be used — i.e. the
    /// glyph set is ASCII or screen-reader mode is active.
    fn uses_static_spinner(&self) -> bool {
        self.accessible || matches!(self.glyphs.mode(), GlyphMode::Ascii)
    }

    /// The spinner glyph for `frame` (a monotonically increasing tick). In
    /// accessible / ASCII mode this is the static [`STATIC_SPINNER_GLYPH`]; in
    /// emoji mode it cycles the braille frames.
    pub fn spinner_glyph(&self, frame: usize) -> &'static str {
        if self.uses_static_spinner() {
            STATIC_SPINNER_GLYPH
        } else {
            BRAILLE_SPINNER_FRAMES[frame % BRAILLE_SPINNER_FRAMES.len()]
        }
    }

    /// The full spinner label for a given activity word (e.g. `"Working"`).
    /// Accessible/ASCII mode renders a flat `Working…` with no animated glyph so
    /// a screen reader announces a stable string; emoji mode prefixes the
    /// current braille frame.
    pub fn spinner_label(&self, word: &str, frame: usize) -> String {
        let word = burin_tui_util::localization::translate(word);
        if self.uses_static_spinner() {
            format!("{word}{STATIC_SPINNER_GLYPH}")
        } else {
            format!("{} {word}\u{2026}", self.spinner_glyph(frame))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::glyphs::{GlyphConcept, GlyphMode};
    use crate::theme::Theme;

    #[test]
    fn default_is_emoji_dark_agent_not_accessible() {
        let cfg = RenderConfig::default();
        assert_eq!(cfg.glyphs.mode(), GlyphMode::Emoji);
        assert_eq!(cfg.palette.theme, Theme::Dark);
        assert!(!cfg.accessible);
        assert_eq!(cfg.glyphs.get(GlyphConcept::StatusOk), "\u{2713}");
    }

    #[test]
    fn resolve_wires_glyph_mode_and_theme() {
        let cfg = RenderConfig::resolve(true, "light", AgentMode::Plan, false);
        assert_eq!(cfg.glyphs.mode(), GlyphMode::Ascii);
        assert_eq!(cfg.palette.theme, Theme::Light);
        assert_eq!(cfg.glyphs.get(GlyphConcept::StatusOk), "OK");
    }

    #[test]
    fn accessible_forces_ascii_even_with_emoji() {
        // no_emoji=false would otherwise pick Emoji; accessible overrides it.
        let cfg = RenderConfig::resolve(false, "dark", AgentMode::default(), true);
        assert_eq!(cfg.glyphs.mode(), GlyphMode::Ascii);
        assert!(cfg.accessible);
    }

    #[test]
    fn mono_downsamples_palette_and_adds_non_hue_diff_emphasis() {
        let cfg = RenderConfig::resolve_with_color_profile(
            false,
            "dark",
            AgentMode::default(),
            false,
            ColorProfile::Mono,
        );
        assert_eq!(cfg.palette.success, ratatui::style::Color::Reset);
        assert_eq!(cfg.palette.danger, ratatui::style::Color::Reset);
        assert_eq!(
            cfg.diff_line_emphasis('+'),
            Some(ratatui::style::Modifier::BOLD)
        );
        assert_eq!(
            cfg.diff_line_emphasis('-'),
            Some(ratatui::style::Modifier::REVERSED)
        );
        assert_eq!(cfg.diff_line_emphasis(' '), None);
    }

    #[test]
    fn with_glyphs_keeps_default_palette() {
        let cfg = RenderConfig::with_glyphs(GlyphSet::ascii());
        assert_eq!(cfg.glyphs.mode(), GlyphMode::Ascii);
        assert_eq!(cfg.palette.theme, Theme::Dark);
        assert!(!cfg.accessible);
    }

    #[test]
    fn accessible_spinner_is_static_working() {
        let cfg = RenderConfig::resolve(false, "dark", AgentMode::default(), true);
        assert_eq!(cfg.spinner_glyph(0), STATIC_SPINNER_GLYPH);
        assert_eq!(cfg.spinner_glyph(7), STATIC_SPINNER_GLYPH);
        assert_eq!(cfg.spinner_label("Working", 3), "Working\u{2026}");
    }

    #[test]
    fn emoji_spinner_cycles_braille_frames() {
        let cfg = RenderConfig::default();
        assert_eq!(cfg.spinner_glyph(0), BRAILLE_SPINNER_FRAMES[0]);
        assert_eq!(cfg.spinner_glyph(11), BRAILLE_SPINNER_FRAMES[1]);
        assert_eq!(
            cfg.spinner_label("Working", 0),
            format!("{} Working\u{2026}", BRAILLE_SPINNER_FRAMES[0])
        );
    }
}
