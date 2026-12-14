//! Data-driven status-line renderer (one separator convention, by construction).
//!
//! The top header and the bottom hint bar used to be hand-concatenated span
//! lists where each adjacent pair was joined by whatever padding the author
//! reached for — a bare `  ` here, a baked-in `· ` there, a `   ` somewhere
//! else. The separators drifted out of sync and every new chip re-litigated the
//! spacing.
//!
//! This module replaces that with a typed [`Segment`] list plus one
//! [`StatusLine`] renderer. The renderer owns *all* separation: it joins every
//! adjacent segment with a single, identical separator ([`separator`]) so
//! consistency is structural — `N` non-empty segments always yield exactly
//! `N - 1` separators, and an absent/empty segment can never leave a dangling
//! one. Segments carry their own styled spans, so the readability palette stays
//! intact; only the spacing between them is normalized here.
//!
//! Optional left/right grouping right-aligns a telemetry cluster (spend/pace)
//! the way SOTA status bars do. Both sides use the same responsive fitter:
//! segments shrink through declared variants, then drop by priority, so narrow
//! terminals show useful compact telemetry instead of dangling separators.

use ratatui::style::Style;
use ratatui::text::{Line, Span};

use burin_tui_state::StatusLineDetail;
use burin_tui_widgets::dim_style_with;

use crate::glyphs::GlyphMode;
use crate::termcaps::ColorProfile;
use crate::RenderConfig;

/// The gap between adjacent status segments. With color, each segment is a
/// tinted chip (see [`tint`]) and the background separates neighbours, so the
/// gap is one plain space. Without color (`NO_COLOR`, a monochrome terminal)
/// there is no background to lean on, so the gap is two plain spaces. No glyph
/// is ever drawn between segments. This is the ONE convention every status line
/// joins with.
pub fn separator(config: &RenderConfig) -> &'static str {
    if has_color(config) {
        " "
    } else {
        "  "
    }
}

fn has_color(config: &RenderConfig) -> bool {
    config.color_profile != ColorProfile::Mono
}

/// Give a segment its chip: one space of padding either side and the palette's
/// muted-surface background on every span that does not already carry its own
/// (the product badge keeps its accent fill). Mono terminals get the spans
/// unchanged.
fn tint(spans: &[Span<'static>], config: &RenderConfig) -> Vec<Span<'static>> {
    if !has_color(config) {
        return spans.to_vec();
    }
    let chip = Style::default().bg(config.palette.surface_muted);
    let mut out = Vec::with_capacity(spans.len() + 2);
    out.push(Span::styled(" ", chip));
    for span in spans {
        let style = if span.style.bg.is_some() {
            span.style
        } else {
            chip.patch(span.style)
        };
        out.push(Span::styled(span.content.clone(), style));
    }
    out.push(Span::styled(" ", chip));
    out
}

/// What a segment represents. The renderer joins every kind with the same
/// separator (consistency is the whole point); `kind` is carried so a caller —
/// or a future renderer tweak — can special-case a segment (e.g. give a
/// [`SegmentKind::Warning`] chip an alert glyph) without reordering the list.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SegmentKind {
    /// The product identity badge (a background-filled chip).
    Badge,
    /// A labelled context field (mode / model / theme / status / skills).
    Field,
    /// A live-session telemetry chip (spend / pace / heartbeat).
    Telemetry,
    /// An emphasized/alert segment.
    Warning,
}

/// Default segment priority. Higher survives longer when the line is too narrow
/// to hold every segment; callers override per segment to encode a drop order.
pub const DEFAULT_PRIORITY: u8 = 128;

// The drop ladder and simplified floor are generated from spec/status-line-items.json
// so the IDE keeps the same chips at the same rungs.
#[path = "status_line_items_generated.rs"]
mod status_line_items_generated;
pub use status_line_items_generated::{priority, SIMPLIFIED_PRIORITY_FLOOR};

/// The lowest priority a segment may carry and still be drawn at `detail`.
fn priority_floor(detail: StatusLineDetail) -> u8 {
    match detail {
        StatusLineDetail::Simplified => SIMPLIFIED_PRIORITY_FLOOR,
        StatusLineDetail::Standard => 0,
    }
}

/// The segments of `group` this detail level draws.
///
/// Filtering happens here, before the width fit, for one reason: the fit
/// appends a trailing `…` to say it hid something it wanted to show. A chip
/// the reader chose to hide is not overflow, and an ellipsis standing in for
/// it would put back the clutter the choice removed. A floor that would empty
/// a non-empty group is ignored rather than obeyed, because an empty status
/// line is worse than a busy one.
fn visible_at_detail(group: &[Segment], floor: u8) -> Vec<Segment> {
    if floor == 0 {
        return group.to_vec();
    }
    let kept: Vec<Segment> = group
        .iter()
        .filter(|segment| segment.priority >= floor)
        .cloned()
        .collect();
    if kept.is_empty() {
        return group.to_vec();
    }
    kept
}

/// One status-line entry: its own styled spans plus a [`SegmentKind`]. Segments
/// own their styling so the renderer never touches color — it only inserts the
/// separators between them.
///
/// `priority` and `variants` drive the responsive fit (see
/// [`StatusLine::render`]): on a narrow terminal the renderer first swaps
/// low-priority segments to their narrower `variants`, then drops whole segments
/// lowest-priority-first, so the right-aligned telemetry never gets clipped.
#[derive(Clone, Debug)]
pub struct Segment {
    /// The styled spans that make up this segment's widest form.
    pub spans: Vec<Span<'static>>,
    /// What this segment represents (see [`SegmentKind`]).
    pub kind: SegmentKind,
    /// Fit priority: higher survives longer. Lower-priority segments shrink and
    /// then drop first when the line does not fit.
    pub priority: u8,
    /// Narrower fallback renderings, widest-first, each replacing `spans`
    /// wholesale. Empty means the segment never shrinks — it only drops.
    pub variants: Vec<Vec<Span<'static>>>,
}

impl Segment {
    /// A segment from pre-styled spans.
    pub fn new(kind: SegmentKind, spans: Vec<Span<'static>>) -> Self {
        Self {
            spans,
            kind,
            priority: DEFAULT_PRIORITY,
            variants: Vec::new(),
        }
    }

    /// A single-span segment with one style.
    pub fn styled(kind: SegmentKind, text: impl Into<String>, style: Style) -> Self {
        Self::new(kind, vec![Span::styled(text.into(), style)])
    }

    /// Set the fit priority (higher survives longer). Builder-style.
    pub fn with_priority(mut self, priority: u8) -> Self {
        self.priority = priority;
        self
    }

    /// Append a narrower fallback rendering (call widest-first). Builder-style.
    pub fn with_variant(mut self, spans: Vec<Span<'static>>) -> Self {
        self.variants.push(spans);
        self
    }

    /// Append a single-span narrower fallback. Builder-style.
    pub fn with_variant_text(self, text: impl Into<String>, style: Style) -> Self {
        self.with_variant(vec![Span::styled(text.into(), style)])
    }

    /// True when the segment carries no visible content (no spans, or only
    /// whitespace). Empty segments are skipped by the renderer so they never
    /// produce a dangling separator.
    pub fn is_empty(&self) -> bool {
        self.spans.iter().all(|s| s.content.trim().is_empty())
    }
}

/// An ordered set of [`Segment`]s split into a left group and an optional
/// right-aligned group. Build it, then [`render`](StatusLine::render) it into a
/// single [`Line`].
#[derive(Clone, Debug, Default)]
pub struct StatusLine {
    left: Vec<Segment>,
    right: Vec<Segment>,
}

impl StatusLine {
    /// An empty status line.
    pub fn new() -> Self {
        Self::default()
    }

    /// Append a left-group segment. No-op for empty segments so callers can push
    /// conditionally-built chips without guarding.
    pub fn push_left(&mut self, segment: Segment) -> &mut Self {
        if !segment.is_empty() {
            self.left.push(segment);
        }
        self
    }

    /// Append a right-aligned segment (telemetry cluster). No-op when empty.
    pub fn push_right(&mut self, segment: Segment) -> &mut Self {
        if !segment.is_empty() {
            self.right.push(segment);
        }
        self
    }

    /// Extend the left group with pre-built spans as one segment, when non-empty.
    pub fn push_left_spans(&mut self, kind: SegmentKind, spans: Vec<Span<'static>>) -> &mut Self {
        self.push_left(Segment::new(kind, spans))
    }

    /// Extend the right group with pre-built spans as one segment, when non-empty.
    pub fn push_right_spans(&mut self, kind: SegmentKind, spans: Vec<Span<'static>>) -> &mut Self {
        self.push_right(Segment::new(kind, spans))
    }

    /// Render into a single [`Line`] for `width` columns.
    ///
    /// The right group (session telemetry — spend / tokens) is laid out first
    /// and is never shrunk or dropped, so it can never be pushed off the trailing
    /// edge. The left group is then fit into the remaining width by one routine
    /// ([`fit_segments`]): it swaps low-priority segments to their narrower
    /// variants, then drops whole segments lowest-priority-first, appending a
    /// trailing ellipsis chip when anything was hidden. The right group is fit
    /// first, then the fitted left group is right-aligned against the reserved
    /// telemetry with a padding gap.
    ///
    /// The reader's chosen [`StatusLineDetail`] is applied first, by dropping
    /// every segment below its floor on the same ladder the width fit already
    /// walks (see [`priority`]). The two therefore cannot disagree about which
    /// chip is expendable.
    pub fn render(&self, width: u16, config: &RenderConfig) -> Line<'static> {
        let sep = separator(config);
        let width = width as usize;
        let floor = priority_floor(config.status_line_detail);
        let visible_left = visible_at_detail(&self.left, floor);
        let visible_right = visible_at_detail(&self.right, floor);
        let right = fit_segments(&visible_right, width, sep, config);
        let right_width = spans_width(&right);

        // Reserve the right group plus a one-column gap; the left group fits into
        // whatever remains. With no right group the left group owns the full
        // width.
        let left_budget = if right.is_empty() {
            width
        } else {
            width.saturating_sub(right_width + 1)
        };
        let left = fit_segments(&visible_left, left_budget, sep, config);

        if right.is_empty() {
            return Line::from(left);
        }

        let left_width = spans_width(&left);
        let mut spans = left;
        // The fit keeps the left group within `left_budget`, so both groups plus a
        // gap fit and we right-align. The `else` only trips in the degenerate case
        // where the right group alone exceeds the terminal width.
        if left_width + right_width < width {
            let pad = width - left_width - right_width;
            spans.push(Span::raw(" ".repeat(pad)));
        } else if !spans.is_empty() {
            spans.push(Span::raw(sep.to_string()));
        }
        spans.extend(right);
        Line::from(spans)
    }
}

/// Fit the left group into `budget` columns. Shrinks low-priority segments
/// through their variants (widest-first) in reverse-priority order, then drops
/// whole segments lowest-priority-first, appending a trailing ellipsis chip when
/// anything was hidden. This is the single place width decisions are made — no
/// per-segment width branching lives in the callers.
fn fit_segments(
    segments: &[Segment],
    budget: usize,
    sep: &str,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    // Empty segments self-omit and never count toward width.
    let mut live: Vec<&Segment> = segments.iter().filter(|s| !s.is_empty()).collect();
    // Chosen variant level per live segment: 0 = `spans`, n = `variants[n - 1]`.
    let mut levels: Vec<usize> = vec![0; live.len()];
    let mut hidden = false;

    loop {
        let spans = assemble_left(&live, &levels, hidden, sep, config);
        if spans_width(&spans) <= budget {
            return spans;
        }
        // 1) Shrink: advance the lowest-priority segment that still has a
        //    narrower variant available.
        if let Some(idx) = lowest_priority_index(&live, |seg, i| levels[i] < seg.variants.len()) {
            levels[idx] += 1;
            continue;
        }
        // 2) Drop: remove the lowest-priority segment outright. Keep the last one
        //    even if it overflows (ratatui clips) — an empty header is worse.
        if live.len() > 1 {
            if let Some(idx) = lowest_priority_index(&live, |_, _| true) {
                live.remove(idx);
                levels.remove(idx);
                hidden = true;
                continue;
            }
        }
        return spans;
    }
}

/// Index of the lowest-priority live segment satisfying `eligible`, or `None`.
/// Ties resolve to the leftmost, so equal-priority segments drop left-first.
fn lowest_priority_index(
    live: &[&Segment],
    eligible: impl Fn(&Segment, usize) -> bool,
) -> Option<usize> {
    (0..live.len())
        .filter(|&idx| eligible(live[idx], idx))
        .min_by_key(|&idx| live[idx].priority)
}

/// Join the live left segments at their chosen variant levels with `sep`,
/// appending a trailing ellipsis chip when `hidden`.
fn assemble_left(
    live: &[&Segment],
    levels: &[usize],
    hidden: bool,
    sep: &str,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    let mut out: Vec<Span<'static>> = Vec::new();
    for (idx, seg) in live.iter().enumerate() {
        let chosen = if levels[idx] == 0 {
            &seg.spans
        } else {
            &seg.variants[levels[idx] - 1]
        };
        if !out.is_empty() {
            out.push(Span::raw(sep.to_string()));
        }
        out.extend(tint(chosen, config));
    }
    if hidden {
        if !out.is_empty() {
            out.push(Span::raw(sep.to_string()));
        }
        out.extend(tint(
            &[Span::styled(
                ellipsis(config).to_string(),
                dim_style_with(config.palette.subtle),
            )],
            config,
        ));
    }
    out
}

/// The overflow indicator: a single ellipsis glyph, ASCII-safe when emoji are
/// disabled.
fn ellipsis(config: &RenderConfig) -> &'static str {
    match config.glyphs.mode() {
        GlyphMode::Ascii => "...",
        GlyphMode::Emoji => "\u{2026}", // …
    }
}

/// Total display width of a span list (unicode-aware, via ratatui's `Span::width`).
fn spans_width(spans: &[Span<'static>]) -> usize {
    spans.iter().map(Span::width).sum()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::glyphs::GlyphSet;

    fn cfg() -> RenderConfig {
        RenderConfig::default()
    }

    fn field(text: &str) -> Segment {
        Segment::styled(SegmentKind::Field, text, Style::default())
    }

    /// Count the plain gaps between chips. A chip's own padding carries the
    /// tint background, so only the unstyled separator spans match.
    fn sep_count(line: &Line<'_>, sep: &str) -> usize {
        line.spans
            .iter()
            .filter(|s| s.content == sep && s.style == Style::default())
            .count()
    }

    /// The text of the last chip, without its padding.
    fn last_chip(line: &Line<'_>) -> String {
        line.spans
            .iter()
            .rev()
            .find(|s| !s.content.trim().is_empty())
            .map(|s| s.content.to_string())
            .unwrap_or_default()
    }

    fn mono() -> RenderConfig {
        RenderConfig {
            color_profile: ColorProfile::Mono,
            ..RenderConfig::default()
        }
    }

    /// The floor is what decides which chips a simplified status line keeps,
    /// so its place on the ladder is the claim, not an implementation detail.
    /// Move a rung across it and this names the chip that changed sides.
    #[test]
    fn the_simplified_floor_keeps_what_the_session_is_doing() {
        for (name, rung) in [
            ("badge", priority::BADGE),
            ("spend", priority::SPEND),
            ("model", priority::MODEL),
            ("state", priority::STATE),
            ("mode", priority::MODE),
            ("heartbeat", priority::HEARTBEAT),
            ("enter: send", priority::HINT_SEND),
            ("ctrl+c: quit", priority::HINT_QUIT),
            ("esc: cancel", priority::HINT_CANCEL),
        ] {
            assert!(
                rung >= SIMPLIFIED_PRIORITY_FLOOR,
                "{name} must survive a simplified status line"
            );
        }
        for (name, rung) in [
            ("theme", priority::THEME),
            ("version", priority::VERSION),
            ("ctrl+t: density", priority::HINT_DENSITY),
            ("skills", priority::SKILLS),
        ] {
            assert!(
                rung < SIMPLIFIED_PRIORITY_FLOOR,
                "{name} must drop from a simplified status line"
            );
        }
    }

    /// A chip the reader chose to hide is not overflow. The width fit marks
    /// what it had to hide with a trailing `…`; a deliberate drop must leave
    /// no such mark, or the choice puts back the clutter it removed.
    #[test]
    fn simplified_drops_low_rungs_without_an_overflow_ellipsis() {
        let mut line = StatusLine::new();
        line.push_left(field("burin").with_priority(priority::BADGE));
        line.push_left(field("model: m").with_priority(priority::MODEL));
        line.push_left(field("theme: dark").with_priority(priority::THEME));
        line.push_left(field("2 skills active").with_priority(priority::SKILLS));

        // Plenty of room: nothing is dropped for width at either level.
        let standard = line.render(200, &cfg());
        let text: String = standard.spans.iter().map(|s| s.content.as_ref()).collect();
        assert!(
            text.contains("theme: dark") && text.contains("2 skills active"),
            "{text:?}"
        );

        let simplified = line.render(
            200,
            &cfg().with_status_line_detail(StatusLineDetail::Simplified),
        );
        let text: String = simplified
            .spans
            .iter()
            .map(|s| s.content.as_ref())
            .collect();
        assert!(
            text.contains("burin") && text.contains("model: m"),
            "{text:?}"
        );
        assert!(!text.contains("theme: dark"), "{text:?}");
        assert!(!text.contains("2 skills active"), "{text:?}");
        assert!(
            !text.contains('\u{2026}'),
            "a chosen drop is not overflow: {text:?}"
        );
        // Two survivors → exactly one separator, no dangling one.
        assert_eq!(sep_count(&simplified, " "), 1);
    }

    /// An empty status line is worse than a busy one, so a floor that would
    /// clear a group is ignored rather than obeyed.
    #[test]
    fn a_floor_that_would_empty_a_group_is_ignored() {
        let mut line = StatusLine::new();
        line.push_left(field("only chip").with_priority(priority::SKILLS));
        let rendered = line.render(
            200,
            &cfg().with_status_line_detail(StatusLineDetail::Simplified),
        );
        let text: String = rendered.spans.iter().map(|s| s.content.as_ref()).collect();
        assert!(text.contains("only chip"), "{text:?}");
    }

    #[test]
    fn n_segments_yield_n_minus_one_identical_separators() {
        let mut line = StatusLine::new();
        line.push_left(field("a"))
            .push_left(field("b"))
            .push_left(field("c"))
            .push_left(field("d"));
        let rendered = line.render(80, &cfg());
        // 4 segments → exactly 3 separators, all identical.
        assert_eq!(sep_count(&rendered, " "), 3);
        // Every separator span is byte-for-byte the same content + style.
        let seps: Vec<_> = rendered
            .spans
            .iter()
            .filter(|s| s.content == " " && s.style == Style::default())
            .collect();
        assert_eq!(seps.len(), 3);
        assert!(seps.windows(2).all(|w| w[0].style == w[1].style));
    }

    #[test]
    fn empty_segments_never_dangle_a_separator() {
        let mut line = StatusLine::new();
        // An empty middle segment (and a whitespace-only one) must not add seps.
        line.push_left(field("a"))
            .push_left(Segment::styled(SegmentKind::Field, "", Style::default()))
            .push_left(Segment::styled(SegmentKind::Field, "   ", Style::default()))
            .push_left(field("b"));
        let rendered = line.render(80, &cfg());
        // Only 2 visible segments survived → exactly 1 separator.
        assert_eq!(sep_count(&rendered, " "), 1);
        // No leading/trailing separator.
        assert_ne!(
            rendered.spans.first().map(|s| s.style),
            Some(Style::default())
        );
        assert_ne!(
            rendered.spans.last().map(|s| s.style),
            Some(Style::default())
        );
    }

    #[test]
    fn right_group_is_aligned_to_the_trailing_edge() {
        let mut line = StatusLine::new();
        line.push_left(field("left"));
        line.push_right(field("RIGHT"));
        let width = 40u16;
        let rendered = line.render(width, &cfg());
        // The rendered line fills the full width and ends with the right group.
        assert_eq!(spans_width(&rendered.spans), width as usize);
        assert_eq!(last_chip(&rendered), "RIGHT");
        // Right-aligned layouts insert a spacer, not the middot separator.
        assert_eq!(sep_count(&rendered, " "), 0);
    }

    #[test]
    fn narrow_terminal_falls_back_to_a_single_inline_separator() {
        let mut line = StatusLine::new();
        line.push_left(field("a-long-left-group-label"));
        line.push_right(field("a-long-right-group-label"));
        // Too narrow to right-align → inline separator keeps the convention.
        let rendered = line.render(20, &cfg());
        assert_eq!(sep_count(&rendered, " "), 1);
    }

    #[test]
    fn without_color_chips_are_separated_by_two_plain_spaces() {
        let config = mono();
        assert_eq!(separator(&config), "  ");
        let mut line = StatusLine::new();
        line.push_left(field("a")).push_left(field("b"));
        let rendered = line.render(80, &config);
        assert_eq!(text_of(&rendered), "a  b");
        assert!(rendered.spans.iter().all(|s| s.style.bg.is_none()));
    }

    #[test]
    fn with_color_each_chip_carries_the_tint_and_no_glyph_separates_them() {
        let config = cfg();
        let mut line = StatusLine::new();
        line.push_left(field("a")).push_left(field("b"));
        let rendered = line.render(80, &config);
        assert_eq!(text_of(&rendered), " a   b ");
        let tinted = rendered
            .spans
            .iter()
            .filter(|s| s.style.bg == Some(config.palette.surface_muted))
            .count();
        assert_eq!(tinted, 6);
    }

    #[test]
    fn right_only_group_still_right_aligns() {
        let mut line = StatusLine::new();
        line.push_right(field("solo"));
        let rendered = line.render(20, &cfg());
        assert_eq!(spans_width(&rendered.spans), 20);
        assert_eq!(last_chip(&rendered), "solo");
    }

    fn text_of(line: &Line<'_>) -> String {
        line.spans.iter().map(|s| s.content.as_ref()).collect()
    }

    #[test]
    fn low_priority_segment_shrinks_to_its_variant_before_dropping() {
        let mut line = StatusLine::new();
        line.push_left(
            Segment::styled(SegmentKind::Field, "mode: agent", Style::default())
                .with_priority(120)
                .with_variant_text("agent", Style::default()),
        );
        line.push_left(
            Segment::styled(SegmentKind::Field, "model: qwen", Style::default()).with_priority(200),
        );
        line.push_right(field("$0.00"));

        // Width 30: the full left group (25) + telemetry doesn't fit, so the
        // lower-priority `mode` segment shrinks to its `agent` variant; the
        // higher-priority `model` stays full and nothing is dropped.
        let rendered = line.render(30, &cfg());
        let text = text_of(&rendered);
        assert!(text.contains("agent"));
        assert!(text.contains("model: qwen"));
        assert!(!text.contains("mode: agent"));
        assert!(!text.contains('\u{2026}')); // no ellipsis: nothing hidden
                                             // Telemetry is never clipped: it is the trailing content.
        assert_eq!(last_chip(&rendered), "$0.00");
    }

    #[test]
    fn lowest_priority_segment_drops_with_ellipsis_and_telemetry_survives() {
        let mut line = StatusLine::new();
        line.push_left(
            Segment::styled(SegmentKind::Field, "mode: agent", Style::default())
                .with_priority(120)
                .with_variant_text("agent", Style::default()),
        );
        line.push_left(
            Segment::styled(SegmentKind::Field, "model: qwen", Style::default()).with_priority(200),
        );
        line.push_right(field("$0.00"));

        // Width 22: even shrunk, both left segments don't fit, so the
        // lowest-priority `mode` drops entirely and an ellipsis chip marks the
        // hidden content. `model` (higher priority) and the telemetry survive.
        let rendered = line.render(22, &cfg());
        let text = text_of(&rendered);
        assert!(text.contains("model: qwen"));
        assert!(text.contains('\u{2026}'));
        assert!(!text.contains("agent")); // mode fully gone, not just shrunk
                                          // The right telemetry is never pushed off — it stays the trailing chip.
        assert_eq!(last_chip(&rendered), "$0.00");
    }

    #[test]
    fn segments_drop_in_ascending_priority_order() {
        let mut line = StatusLine::new();
        line.push_left(
            Segment::styled(SegmentKind::Field, "skills", Style::default()).with_priority(60),
        );
        line.push_left(
            Segment::styled(SegmentKind::Field, "theme", Style::default()).with_priority(100),
        );
        line.push_left(
            Segment::styled(SegmentKind::Field, "model", Style::default()).with_priority(200),
        );
        line.push_right(field("$"));

        // Enough room for two of the three left segments (plus separators and the
        // ellipsis) but not all three: the lowest-priority `skills` drops first.
        let rendered = line.render(26, &cfg());
        let text = text_of(&rendered);
        assert!(text.contains("model"));
        assert!(text.contains("theme"));
        assert!(!text.contains("skills"));
        assert!(text.contains('\u{2026}'));
        assert_eq!(last_chip(&rendered), "$");
    }

    #[test]
    fn width_narrower_than_right_group_saturates_without_panic() {
        let mut line = StatusLine::new();
        line.push_left(
            Segment::styled(SegmentKind::Field, "mode: agent", Style::default())
                .with_priority(120)
                .with_variant_text("agent", Style::default()),
        );
        // A right group (15 cols) wider than the whole terminal. The budget math
        // must saturate to zero rather than underflowing usize; the right group
        // is still emitted as a last resort even though it cannot fully fit.
        line.push_right(field("$0.00, 150 tok"));

        // Width below the right group's own width — the classic subtraction trap.
        let rendered = line.render(10, &cfg());
        let text = text_of(&rendered);
        assert!(text.contains("150 tok"));
        // The two groups fall back to a single inline separator (no dangling
        // trailing separator, no right-align padding).
        assert_eq!(sep_count(&rendered, " "), 1);

        // Degenerate widths (below the right group and zero) must not panic.
        let _ = line.render(3, &cfg());
        let _ = line.render(0, &cfg());
    }

    #[test]
    fn right_group_uses_variants_before_overflowing() {
        let mut line = StatusLine::new();
        line.push_left(field("left"));
        line.push_right(
            Segment::styled(SegmentKind::Telemetry, "$0.00, 0 tok", Style::default())
                .with_variant_text("$0.00", Style::default()),
        );
        let rendered = line.render(12, &cfg());
        let text = text_of(&rendered);
        assert!(text.trim_end().ends_with("$0.00"), "{text}");
        assert!(!text.contains("0 tok"), "{text}");
    }

    #[test]
    fn ascii_mode_ellipsis_is_pure_ascii() {
        let ascii = RenderConfig::with_glyphs(GlyphSet::ascii());
        let mut line = StatusLine::new();
        line.push_left(
            Segment::styled(SegmentKind::Field, "alpha", Style::default()).with_priority(60),
        );
        line.push_left(
            Segment::styled(SegmentKind::Field, "bravo", Style::default()).with_priority(200),
        );
        line.push_right(field("R"));
        let rendered = line.render(13, &ascii);
        let text = text_of(&rendered);
        assert!(text.contains("..."));
        assert!(!text.contains('\u{2026}'));
    }
}
