//! WCAG AA contrast floor for the muted text the render path actually paints
//! (bc#6322).
//!
//! The falsifier here is the **ratio**, not the code shape. Each case runs a
//! real public render function, finds its muted rows by their *text*, reads the
//! foreground the renderer attached to them, and measures that color against
//! the resolved palette's background. A test that asserted "the muted helper
//! now takes a palette" would pass while the rendered color stayed illegible;
//! this one cannot.
//!
//! Measured against the two backgrounds, before and after routing muted text
//! through the resolved palette's `subtle` role:
//!
//! | theme | before (`#6d7984`) | after (`subtle`) |
//! | --- | --- | --- |
//! | Cornflower Garden dark (`#0b1020`) | 4.25:1 | 9.39:1 |
//! | Cornflower Garden light (`#f8fafc`) | 4.25:1 | 7.24:1 |
//!
//! 4.25:1 is the ceiling for any single theme-neutral color against both
//! backgrounds, so the pre-change palette fails this test by construction.
//!
//! **What this does not cover.** The TUI never paints `palette.background`; it
//! draws onto whatever background the terminal already shows. These ratios are
//! therefore the ratios a user sees only when the resolved theme matches the
//! terminal — which is what makes `theme: auto` detection load-bearing rather
//! than cosmetic (see `theme::resolve_theme_in_env`).

use std::time::Instant;

use burin_tui_render::glyphs::{GlyphMode, GlyphSet};
use burin_tui_render::theme::ThemePack;
use burin_tui_render::{linear_text, spend_hud_spans, Palette, RenderConfig, Theme};
use burin_tui_state::{AgentMode, RuntimeStore, SpendLimits, TimelineStore};
use burin_tui_widgets::contrast_ratio;
use ratatui::text::Span;

/// The WCAG 2.1 level AA floor for normal-size text.
const AA: f64 = 4.5;

/// Every resolved palette the TUI can run under.
fn every_resolved_palette() -> Vec<Palette> {
    let mut palettes = Vec::new();
    for pack in [ThemePack::CornflowerGarden, ThemePack::HeritageViolet] {
        for theme in [Theme::Dark, Theme::Light] {
            palettes.push(Palette::for_pack(pack, theme, AgentMode::Agent));
        }
    }
    palettes
}

fn config_for(palette: Palette) -> RenderConfig {
    RenderConfig::new(GlyphSet::new(GlyphMode::Ascii), palette)
}

/// Measure one rendered span's foreground against the background the palette
/// assumes, and fail with the actual ratio when it is under AA.
fn assert_span_clears_aa(span: &Span<'static>, palette: Palette, what: &str) {
    let foreground = span.style.fg.unwrap_or_else(|| {
        panic!(
            "{what} on {:?}/{:?} carries no explicit foreground, so it \
             inherits the terminal's default and its contrast is unknowable",
            palette.pack, palette.theme
        )
    });
    let ratio = contrast_ratio(foreground, palette.background).unwrap_or_else(|| {
        panic!(
            "{what} on {:?}/{:?} uses {foreground:?}, which is not a 24-bit color, \
             so its contrast cannot be measured",
            palette.pack, palette.theme
        )
    });
    assert!(
        ratio >= AA,
        "{what} on {:?}/{:?} renders {foreground:?} against {:?}: {ratio:.2}:1, \
         below the {AA}:1 WCAG AA floor",
        palette.pack,
        palette.theme,
        palette.background
    );
}

/// The screen-reader/linear transcript is the surface an accessibility floor
/// matters most on. Its `[event]`/`[tool]`/`[notice]` landmark tags are muted
/// so the prose reads as primary; muted must still mean legible.
#[test]
fn linear_transcript_landmark_tags_clear_wcag_aa_on_every_palette() {
    for palette in every_resolved_palette() {
        let config = config_for(palette);
        let text = linear_text(
            &TimelineStore::new(),
            &RuntimeStore::new(),
            &config,
            0,
            Instant::now(),
        );

        // Anchor on the rendered *text*, never on the color: the tag is muted
        // by construction, so whatever foreground it carries is the muted
        // foreground under test.
        let tags: Vec<&Span<'static>> = text
            .lines
            .iter()
            .flat_map(|line| line.spans.iter())
            .filter(|span| span.content.as_ref() == "[event]")
            .collect();
        assert!(
            !tags.is_empty(),
            "the linear transcript no longer emits an `[event]` landmark tag, so this \
             contrast floor is measuring nothing on {:?}/{:?}",
            palette.pack,
            palette.theme
        );
        for tag in tags {
            assert_span_clears_aa(tag, palette, "the linear `[event]` landmark tag");
        }
    }
}

/// The spend HUD renders its figures muted when no cap is set. These are the
/// numbers a user checks mid-run, so they cannot be the faintest thing on the
/// screen.
#[test]
fn uncapped_spend_hud_figures_clear_wcag_aa_on_every_palette() {
    for palette in every_resolved_palette() {
        let config = config_for(palette);
        let spans = spend_hud_spans(0.0041, 900, 30, SpendLimits::default(), &config);

        let figures: Vec<&Span<'static>> = spans
            .iter()
            .filter(|span| span.content.contains("900 in / 30 out"))
            .collect();
        assert!(
            !figures.is_empty(),
            "the uncapped spend HUD no longer emits its `900 in / 30 out` token split, so \
             this contrast floor is measuring nothing on {:?}/{:?}",
            palette.pack,
            palette.theme
        );
        for figure in figures {
            assert_span_clears_aa(figure, palette, "the uncapped spend HUD token split");
        }
    }
}
