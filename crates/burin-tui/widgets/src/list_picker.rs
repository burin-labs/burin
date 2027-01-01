//! Generic, stateful list picker — the machinery behind the app's
//! model/sessions/transcript-search pickers and slash/file-mention menus.
//!
//! A Rust port of the navigation + filter + windowing semantics shared across
//! the TS components:
//! - `tui/src/components/list-picker.tsx`
//! - `tui/src/components/model-picker.tsx`
//! - `tui/src/components/sessions-picker.tsx`
//! - `tui/src/components/slash-command-menu.tsx`
//! - `tui/src/components/file-mention-picker.tsx`
//!
//! This widget owns its own state (query, selection, items) and is pure
//! ratatui — it has no engine/state/harn dependency. The host drives it via
//! [`ListPicker::set_query`], [`ListPicker::move_up`]/[`ListPicker::move_down`]
//! (and the page variants), reads [`ListPicker::selected`], and paints with
//! [`ListPicker::render`].
//!
//! ## Parity notes vs the TS sources
//! - Navigation clamps to `[0, len)` and never wraps, matching the TS `clamp`
//!   helper used by every picker.
//! - The visible window keeps the selection [`WINDOW_TOP_PAD`] rows from the
//!   top when scrolling down (TS `computeWindowStart` in `list-picker.tsx` /
//!   `model-picker.tsx`). `sessions-picker.tsx` centers instead; we follow the
//!   top-pad behavior since it is the one shared by the generic picker and the
//!   model picker.
//! - Filtering delegates Unicode-aware subsequence matching and ranking to
//!   Nucleo over `label`, `badge`, and `detail`.
//! - The selected row renders with a reversed (highlighted) style and a `> `
//!   caret; others get a two-space gutter — mirroring the `› `/`▶ ` caret +
//!   `selectedBackground` highlight the TS rows use.

use std::cell::{Cell, RefCell};
use std::cmp::Reverse;

use burin_tui_util::text::truncate_to_width;
use nucleo_matcher::pattern::Pattern;
use nucleo_matcher::{Config, Matcher};
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Borders, Paragraph};
use ratatui::Frame;

use crate::fuzzy::{fuzzy_text_score, pattern};
use crate::style::dim_style_with;

/// Rows a page key moves before the first draw has measured the box.
const DEFAULT_VISIBLE_WINDOW: usize = 10;

/// Rows the list keeps in a small box, before the filter and footer lines.
const MIN_VISIBLE_ROWS: u16 = 3;

/// Rows the selection is held from the top of the window while scrolling down,
/// so a down-arrow always reveals look-ahead. Mirrors the TS `WINDOW_TOP_PAD`
/// (2).
const WINDOW_TOP_PAD: usize = 2;

/// One selectable row. `id` is a stable host-owned handle (e.g. a model value
/// or session id); `label` is the primary text; `detail` is optional secondary
/// text shown dim after the label and also folded into fuzzy matching.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PickerItem {
    /// Stable identifier the host maps back to its own model.
    pub id: String,
    /// Primary display text and main fuzzy-match target.
    pub label: String,
    /// Optional short row badge, e.g. a slash-command category.
    pub badge: Option<String>,
    /// Optional secondary text (shown dim; also matched against).
    pub detail: Option<String>,
    /// Match-only synonyms and aliases. Never rendered; folded into fuzzy
    /// matching so command-palette search can hit provenance and nicknames
    /// without compressing them into the visible label.
    pub keywords: Option<String>,
    /// Other names of this row. A filter also matches them, and the row shows
    /// the matched one when its label does not explain the match.
    pub aliases: Vec<String>,
    /// A non-selectable group header / separator row. Rendered as a bold
    /// subheading, skipped by navigation and confirm, and dropped from the
    /// filtered view while a query is active so matches stay flat + clean.
    pub is_header: bool,
}

impl PickerItem {
    /// Build an item with just an id + label and no detail.
    pub fn new(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            badge: None,
            detail: None,
            keywords: None,
            aliases: Vec::new(),
            is_header: false,
        }
    }

    /// Build an item with a detail line.
    pub fn with_detail(
        id: impl Into<String>,
        label: impl Into<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            badge: None,
            detail: Some(detail.into()),
            keywords: None,
            aliases: Vec::new(),
            is_header: false,
        }
    }

    /// Build an item with a short badge and a detail line.
    pub fn with_badge_detail(
        id: impl Into<String>,
        label: impl Into<String>,
        badge: impl Into<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            badge: Some(badge.into()),
            detail: Some(detail.into()),
            keywords: None,
            aliases: Vec::new(),
            is_header: false,
        }
    }

    /// Attach match-only keywords without changing the visible row.
    pub fn with_keywords(mut self, keywords: impl Into<String>) -> Self {
        let value = keywords.into();
        self.keywords = if value.trim().is_empty() {
            None
        } else {
            Some(value)
        };
        self
    }

    /// Build a non-selectable group-header / separator row. It renders as a
    /// bold subheading; navigation and confirm skip it.
    pub fn header(label: impl Into<String>) -> Self {
        Self {
            id: String::new(),
            label: label.into(),
            badge: None,
            detail: None,
            keywords: None,
            aliases: Vec::new(),
            is_header: true,
        }
    }
}

/// A stateful, filterable, scrollable list picker over [`PickerItem`]s.
#[derive(Clone, Debug)]
pub struct ListPicker {
    items: Vec<PickerItem>,
    query: String,
    /// Selection index *into the filtered view*, clamped to `[0, len)`.
    selected: usize,
    /// Number of rows the last drawn box had room for.
    visible_window: Cell<usize>,
    matcher: RefCell<Matcher>,
}

impl ListPicker {
    /// Create a picker over `items` with an empty query and the default window.
    pub fn new(items: Vec<PickerItem>) -> Self {
        let mut picker = Self {
            items,
            query: String::new(),
            selected: 0,
            visible_window: Cell::new(DEFAULT_VISIBLE_WINDOW),
            matcher: RefCell::new(prefix_matcher()),
        };
        // A leading group header must never be the initial selection.
        picker.selected = picker.first_selectable();
        picker
    }

    /// Set the filter query and reset the selection to the top match (TS
    /// pickers reset `selectedIndex` to 0 on every filter edit).
    pub fn set_query(&mut self, query: impl Into<String>) {
        self.query = query.into();
        self.selected = self.first_selectable();
    }

    /// Append a single character to the query (host-side text entry).
    pub fn push_query_char(&mut self, ch: char) {
        self.query.push(ch);
        self.selected = self.first_selectable();
    }

    /// Delete the last character of the query (backspace). No-op when empty.
    pub fn backspace_query(&mut self) {
        if self.query.pop().is_some() {
            self.selected = self.first_selectable();
        }
    }

    /// The current filter query.
    pub fn query(&self) -> &str {
        &self.query
    }

    /// Move the selection up one row, skipping non-selectable headers and
    /// clamping at the top.
    pub fn move_up(&mut self) {
        let filtered = self.filtered_indices();
        let current = self.clamped_selected(filtered.len());
        if let Some(next) = self.step_selectable(&filtered, current, -1) {
            self.selected = next;
        }
    }

    /// Move the selection down one row, skipping non-selectable headers and
    /// clamping at the bottom.
    pub fn move_down(&mut self) {
        let filtered = self.filtered_indices();
        let current = self.clamped_selected(filtered.len());
        if let Some(next) = self.step_selectable(&filtered, current, 1) {
            self.selected = next;
        }
    }

    /// Page the selection up by one window height, then snap onto the nearest
    /// selectable row (preferring upward).
    pub fn page_up(&mut self) {
        self.set_selected(
            self.selected.saturating_sub(self.visible_window.get()),
            false,
        );
    }

    /// Page the selection down by one window height, then snap onto the nearest
    /// selectable row (preferring downward).
    pub fn page_down(&mut self) {
        self.set_selected(self.selected + self.visible_window.get(), true);
    }

    /// Clamp a candidate against the filtered length, then snap it onto the
    /// nearest selectable (non-header) row. `prefer_down` decides which way to
    /// search first when the candidate lands on a header.
    fn set_selected(&mut self, candidate: usize, prefer_down: bool) {
        let filtered = self.filtered_indices();
        let len = filtered.len();
        if len == 0 {
            self.selected = 0;
            return;
        }
        let clamped = candidate.min(len - 1);
        self.selected = self.snap_selectable(&filtered, clamped, prefer_down);
    }

    /// The currently highlighted item, or `None` when the filtered view has no
    /// selectable rows. A header is never returned (confirm ignores headers).
    pub fn selected(&self) -> Option<&PickerItem> {
        let filtered = self.filtered_indices();
        if filtered.is_empty() {
            return None;
        }
        let index = self.snap_selectable(&filtered, self.clamped_selected(filtered.len()), true);
        filtered
            .get(index)
            .map(|&i| &self.items[i])
            .filter(|item| !item.is_header)
    }

    /// First selectable (non-header) view index, or `0` when none exist.
    fn first_selectable(&self) -> usize {
        let filtered = self.filtered_indices();
        self.snap_selectable(&filtered, 0, true)
    }

    /// Whether the row at `view` in `filtered` is a non-selectable header.
    fn is_header_at(&self, filtered: &[usize], view: usize) -> bool {
        filtered.get(view).is_some_and(|&i| self.items[i].is_header)
    }

    /// Step from `from` in `step` direction (±1) to the next selectable row,
    /// clamped at the ends. Returns `None` when there is no selectable row
    /// beyond `from` in that direction (so the caller leaves the selection put).
    fn step_selectable(&self, filtered: &[usize], from: usize, step: i32) -> Option<usize> {
        let len = filtered.len();
        if len == 0 {
            return None;
        }
        let mut view = from as i64;
        loop {
            view += i64::from(step);
            if view < 0 || view as usize >= len {
                return None;
            }
            if !self.is_header_at(filtered, view as usize) {
                return Some(view as usize);
            }
        }
    }

    /// Snap `start` onto the nearest selectable row, searching the preferred
    /// direction first and then the other. Falls back to `start` when every
    /// row is a header (degenerate).
    fn snap_selectable(&self, filtered: &[usize], start: usize, prefer_down: bool) -> usize {
        if filtered.is_empty() {
            return 0;
        }
        if !self.is_header_at(filtered, start) {
            return start;
        }
        let first = if prefer_down { 1 } else { -1 };
        self.step_selectable(filtered, start, first)
            .or_else(|| self.step_selectable(filtered, start, -first))
            .unwrap_or(start)
    }

    /// The selection index into the *filtered* view, clamped to the current
    /// match count.
    pub fn selected_index(&self) -> usize {
        self.clamped_selected(self.filtered_indices().len())
    }

    /// Number of items that pass the current filter.
    pub fn filtered_len(&self) -> usize {
        self.filtered_indices().len()
    }

    /// Total number of items, ignoring the filter.
    pub fn total_len(&self) -> usize {
        self.items.len()
    }

    /// The filtered items, in ranked order. Useful for tests and hosts that
    /// want to project the visible set themselves.
    pub fn filtered_items(&self) -> Vec<&PickerItem> {
        self.filtered_indices()
            .into_iter()
            .map(|i| &self.items[i])
            .collect()
    }

    fn clamped_selected(&self, len: usize) -> usize {
        if len == 0 {
            0
        } else {
            self.selected.min(len - 1)
        }
    }

    /// Indices into `self.items` that pass the filter, sorted by descending
    /// fuzzy score. An empty query keeps the original order (every item scores
    /// the same `empty` weight, and the sort is stable).
    fn filtered_indices(&self) -> Vec<usize> {
        if self.query.is_empty() {
            return (0..self.items.len()).collect();
        }
        let pattern = pattern(&self.query);
        let mut matcher = self.matcher.borrow_mut();
        let mut scored: Vec<(usize, u32)> = self
            .items
            .iter()
            .enumerate()
            .filter(|(_, item)| !item.is_header)
            .filter_map(|(index, item)| {
                item_score(item, &pattern, &mut matcher).map(|score| (index, score))
            })
            .collect();
        // Descending score; ties keep original order (stable sort).
        scored.sort_by_key(|&(_, score)| Reverse(score));
        scored.into_iter().map(|(index, _)| index).collect()
    }

    /// Window start so the selection sits `WINDOW_TOP_PAD` rows from the top
    /// when there is room. Port of the TS `computeWindowStart`.
    fn window_start(&self, selected: usize, total: usize) -> usize {
        if total <= self.visible_window.get() {
            return 0;
        }
        if selected < WINDOW_TOP_PAD {
            return 0;
        }
        let desired = selected - WINDOW_TOP_PAD;
        let max_start = total - self.visible_window.get();
        desired.min(max_start)
    }

    /// Draw the picker into `area`: a query line, the windowed/ranked list with
    /// the selection highlighted, and a footer when the list overflows the
    /// window. `title` is shown in the surrounding rounded border.
    ///
    /// `muted` is the caller's resolved-theme muted foreground (the render
    /// path passes `config.palette.subtle`). This widget crate is theme-free by
    /// design, so the secondary rows — the filter hint, the empty/footer lines,
    /// and each row's badge + detail — cannot pick a color that clears WCAG AA
    /// on their own; the host that knows the resolved theme supplies it
    /// (bc#6322).
    pub fn render(&self, frame: &mut Frame, area: Rect, title: &str, muted: Color) {
        let block = Block::default()
            .title(title)
            .borders(Borders::ALL)
            .border_type(BorderType::Rounded);
        let inner = block.inner(area);
        frame.render_widget(block, area);

        let filtered = self.filtered_indices();
        let total = filtered.len();
        let selected = self.snap_selectable(&filtered, self.clamped_selected(total), true);

        // Layout inside the border: query line, list body, footer line.
        let chunks = Layout::vertical([
            Constraint::Length(1),
            Constraint::Min(MIN_VISIBLE_ROWS),
            Constraint::Length(1),
        ])
        .split(inner);
        self.visible_window
            .set(usize::from(chunks[1].height).max(1));

        // Query line.
        let query_line = if self.query.is_empty() {
            Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("filter: "),
                    dim_style_with(muted),
                ),
                Span::styled(
                    burin_tui_util::localization::translate("(type to filter)"),
                    dim_style_with(muted),
                ),
            ])
        } else {
            Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("filter: "),
                    dim_style_with(muted),
                ),
                Span::raw(self.query.clone()),
            ])
        };
        frame.render_widget(Paragraph::new(query_line), chunks[0]);

        // List body.
        if total == 0 {
            let empty = if self.items.is_empty() {
                "No items."
            } else {
                "No matches."
            };
            frame.render_widget(
                Paragraph::new(Span::styled(empty, dim_style_with(muted))),
                chunks[1],
            );
            frame.render_widget(
                Paragraph::new(Span::styled(
                    self.footer_text(0, total, 0, 0, usize::from(chunks[2].width)),
                    dim_style_with(muted),
                )),
                chunks[2],
            );
            return;
        }

        let window_start = self.window_start(selected, total);
        let window_end = (window_start + self.visible_window.get()).min(total);
        let pattern = pattern(&self.query);
        let mut matcher = self.matcher.borrow_mut();
        let rows: Vec<Line> = filtered[window_start..window_end]
            .iter()
            .enumerate()
            .map(|(offset, &item_index)| {
                let view_index = window_start + offset;
                let item = &self.items[item_index];
                item_line(
                    item,
                    matched_alias(item, &pattern, &mut matcher),
                    view_index == selected,
                    chunks[1].width,
                    muted,
                )
            })
            .collect();
        frame.render_widget(Paragraph::new(rows), chunks[1]);

        frame.render_widget(
            Paragraph::new(Span::styled(
                self.footer_text(
                    selected + 1,
                    total,
                    window_start,
                    window_end,
                    usize::from(chunks[2].width),
                ),
                dim_style_with(muted),
            )),
            chunks[2],
        );
    }

    fn footer_text(
        &self,
        ordinal: usize,
        filtered_total: usize,
        window_start: usize,
        window_end: usize,
        width: usize,
    ) -> String {
        let mut footer = if filtered_total == self.items.len() {
            burin_tui_util::localized_format!(
                "{ordinal} of {filtered_total}",
                filtered_total = filtered_total,
                ordinal = ordinal
            )
        } else {
            burin_tui_util::localized_format!(
                "{ordinal} of {filtered_total} matches, {} total",
                self.items.len(),
                filtered_total = filtered_total,
                ordinal = ordinal
            )
        };
        if window_end < filtered_total {
            footer.push_str(&burin_tui_util::localized_format!(
                ", {} more below",
                filtered_total - window_end
            ));
        } else if window_start > 0 {
            footer.push_str(&burin_tui_util::localized_format!(
                ", {window_start} above",
                window_start = window_start
            ));
        }
        if filtered_total > 0 {
            footer.push_str(", enter choose");
        }
        truncate_to_width(&footer, width)
    }
}

fn prefix_matcher() -> Matcher {
    let mut config = Config::DEFAULT;
    config.prefer_prefix = true;
    Matcher::new(config)
}

fn item_score(item: &PickerItem, pattern: &Pattern, matcher: &mut Matcher) -> Option<u32> {
    [
        Some(item.label.as_str()),
        item.badge.as_deref(),
        item.detail.as_deref(),
        item.keywords.as_deref(),
    ]
    .into_iter()
    .flatten()
    .chain(item.aliases.iter().map(String::as_str))
    .filter_map(|candidate| fuzzy_text_score(candidate, pattern, matcher))
    .max()
}

/// The other name that made this row match, when it matches better than the
/// label does and no other text of the row matches better still.
fn matched_alias<'a>(
    item: &'a PickerItem,
    pattern: &Pattern,
    matcher: &mut Matcher,
) -> Option<&'a str> {
    let best = item_score(item, pattern, matcher)?;
    let label = fuzzy_text_score(&item.label, pattern, matcher);
    item.aliases
        .iter()
        .map(String::as_str)
        .find(|alias| fuzzy_text_score(alias, pattern, matcher) == Some(best))
        .filter(|_| label < Some(best))
}

/// Build the styled [`Line`] for one row: `> ` caret + label (+ dim detail).
/// The selected row reverses fg/bg and bolds, mirroring the TS
/// `selectedBackground` highlight.
fn item_line(
    item: &PickerItem,
    matched_alias: Option<&str>,
    is_selected: bool,
    width: u16,
    muted: Color,
) -> Line<'static> {
    // A group header is a bold, caret-less subheading — never highlighted,
    // never selectable. Its models render indented beneath it.
    if item.is_header {
        let label = truncate_to_width(&item.label, usize::from(width));
        return Line::from(Span::styled(
            label,
            Style::default().add_modifier(Modifier::BOLD),
        ));
    }
    let caret = if is_selected { "> " } else { "  " };
    let available = usize::from(width).saturating_sub(caret.chars().count());
    let mut label = item.label.clone();
    if let Some(alias) = matched_alias {
        // Both names only if the badge and the first fact, a model's provider, fit too.
        let both = format!("{label} ({alias})");
        let badge = item.badge.as_deref().unwrap_or_default();
        let detail = item.detail.as_deref().unwrap_or_default();
        let fact = detail.split(", ").next().unwrap_or_default();
        let fits = Span::raw(format!("{both} [{badge}]  {fact}…")).width() <= available;
        label = if fits { both } else { alias.to_string() };
    }
    let label = Span::raw(truncate_to_width(&label, available));
    let mut used = label.width();
    let mut spans = vec![Span::raw(caret), label];
    if let Some(badge) = item.badge.as_deref().filter(|badge| !badge.is_empty()) {
        let badge_available = available.saturating_sub(used + 3);
        if badge_available > 0 {
            let badge = truncate_to_width(badge, badge_available);
            used += Span::raw(badge.as_str()).width() + 3;
            spans.push(Span::styled(format!(" [{badge}]"), dim_style_with(muted)));
        }
    }
    if let Some(detail) = item.detail.as_deref() {
        let detail_available = available.saturating_sub(used + 2);
        if !detail.is_empty() && detail_available > 0 {
            let detail = truncate_to_width(detail, detail_available);
            spans.push(Span::styled(format!("  {detail}"), dim_style_with(muted)));
        }
    }
    let mut line = Line::from(spans);
    if is_selected {
        line = line.style(Style::default().add_modifier(Modifier::BOLD | Modifier::REVERSED));
    }
    line
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_util::test_backend::terminal;

    /// Stand-in for the host's resolved muted role. The widget crate has no
    /// palette, so tests pass the dark theme's `subtle` value the render path
    /// would supply.
    const TEST_MUTED: Color = Color::Rgb(0xaa, 0xb8, 0xca);

    fn sample_items() -> Vec<PickerItem> {
        vec![
            PickerItem::with_detail("a", "alpha", "first letter"),
            PickerItem::with_detail("b", "beta", "second"),
            PickerItem::new("g", "gamma"),
            PickerItem::new("d", "delta"),
        ]
    }

    #[test]
    fn empty_query_keeps_all_items_in_order() {
        let picker = ListPicker::new(sample_items());
        let ids: Vec<&str> = picker
            .filtered_items()
            .iter()
            .map(|i| i.id.as_str())
            .collect();
        assert_eq!(ids, ["a", "b", "g", "d"]);
    }

    #[test]
    fn filter_ranks_and_excludes() {
        let mut picker = ListPicker::new(sample_items());
        picker.set_query("a");
        // "alpha" (prefix) ranks above "beta"/"gamma"/"delta" (contains/subseq).
        // None of these score 0 for "a", so check ordering puts alpha first.
        let items = picker.filtered_items();
        assert_eq!(items.first().unwrap().id, "a");

        picker.set_query("zzz");
        assert_eq!(picker.filtered_len(), 0);
        assert!(picker.selected().is_none());
    }

    #[test]
    fn filter_matches_against_detail_text() {
        let mut picker = ListPicker::new(sample_items());
        // "letter" only appears in alpha's detail ("first letter").
        picker.set_query("letter");
        let items = picker.filtered_items();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "a");
    }

    #[test]
    fn filter_matches_against_badge_text() {
        let mut picker = ListPicker::new(vec![
            PickerItem::with_badge_detail("model", "/model", "Runtime", "Switch model."),
            PickerItem::with_badge_detail("review", "/review", "Workspace", "Review edits."),
        ]);
        picker.set_query("runtime");
        let items = picker.filtered_items();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "model");
    }

    #[test]
    fn filter_matches_keywords_without_rendering_them() {
        let mut picker = ListPicker::new(vec![
            PickerItem::with_detail("oss", "GPT-OSS 120B", "Groq, effort high")
                .with_keywords("managed groq gpt oss 120b"),
            PickerItem::with_detail("other", "Other", "elsewhere"),
        ]);
        picker.set_query("managed");
        let items = picker.filtered_items();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "oss");
        assert!(!items[0].label.contains("managed"));
    }

    #[test]
    fn movement_clamps_at_both_ends() {
        let mut picker = ListPicker::new(sample_items());
        // Up at the top stays at 0.
        picker.move_up();
        assert_eq!(picker.selected_index(), 0);
        // Walk past the bottom; clamps to last index (3).
        for _ in 0..10 {
            picker.move_down();
        }
        assert_eq!(picker.selected_index(), 3);
        assert_eq!(picker.selected().unwrap().id, "d");
        // Back up clamps to 0.
        for _ in 0..10 {
            picker.move_up();
        }
        assert_eq!(picker.selected_index(), 0);
    }

    #[test]
    fn paging_moves_by_window_and_clamps() {
        let items: Vec<PickerItem> = (0..30)
            .map(|n| PickerItem::new(n.to_string(), format!("item-{n}")))
            .collect();
        let mut picker = ListPicker::new(items);
        picker.page_down();
        assert_eq!(picker.selected_index(), 10);
        picker.page_down();
        assert_eq!(picker.selected_index(), 20);
        // Past the end clamps to 29.
        picker.page_down();
        picker.page_down();
        assert_eq!(picker.selected_index(), 29);
        picker.page_up();
        assert_eq!(picker.selected_index(), 19);
    }

    #[test]
    fn editing_query_resets_selection() {
        let mut picker = ListPicker::new(sample_items());
        picker.move_down();
        picker.move_down();
        assert_eq!(picker.selected_index(), 2);
        picker.push_query_char('a');
        assert_eq!(picker.selected_index(), 0);
        assert_eq!(picker.query(), "a");
        picker.backspace_query();
        assert_eq!(picker.query(), "");
    }

    #[test]
    fn window_start_keeps_selection_near_top() {
        let picker = ListPicker::new(
            (0..30)
                .map(|n| PickerItem::new(n.to_string(), format!("item-{n}")))
                .collect(),
        );
        // Total fits? No (30 > 10). Selection 0/1 pins to start.
        assert_eq!(picker.window_start(0, 30), 0);
        assert_eq!(picker.window_start(1, 30), 0);
        // Selection 5 -> 5 - 2 = 3.
        assert_eq!(picker.window_start(5, 30), 3);
        // Near the end clamps to max_start = 30 - 10 = 20.
        assert_eq!(picker.window_start(29, 30), 20);
    }

    #[test]
    fn rows_fill_the_box_and_the_last_one_stays_visible() {
        let items = (0..30).map(|n| PickerItem::new(n.to_string(), format!("item-{n}")));
        let mut picker = ListPicker::new(items.collect());
        for (height, rows) in [(24, 20), (13, 9), (7, 3)] {
            picker.set_query("");
            for _ in 0..30 {
                picker.move_down();
            }
            let mut terminal = terminal(40, height);
            terminal
                .draw(|f| picker.render(f, f.area(), "Model", TEST_MUTED))
                .unwrap();
            let screen = terminal.backend().to_string();
            assert_eq!(screen.matches("item-").count(), rows, "{screen}");
            assert!(screen.contains("> item-29"), "{screen}");
        }
    }

    #[test]
    fn a_row_found_by_another_name_shows_that_name() {
        let mut item = PickerItem::with_detail("v4", "DeepSeek V4 Pro", "Together");
        item.aliases = vec!["tog-deepseek".into(), "together-v4".into()];
        let mut picker = ListPicker::new(vec![item, PickerItem::new("other", "Other")]);
        for (query, row) in [
            ("", "> DeepSeek V4 Pro  Together"),
            ("deepseek v4", "> DeepSeek V4 Pro  Together"),
            ("tog-deep", "> DeepSeek V4 Pro (tog-deepseek)  Together"),
        ] {
            picker.set_query(query);
            let mut terminal = terminal(60, 8);
            terminal
                .draw(|f| picker.render(f, f.area(), "Model", TEST_MUTED))
                .unwrap();
            let screen = terminal.backend().to_string();
            assert!(screen.contains(row), "{query}: {screen}");
        }
    }

    #[test]
    fn item_line_ellipsizes_long_rows_to_the_available_width() {
        let item = PickerItem::with_detail(
            "workflow",
            "/workflow",
            "Runtime, Inspect, run, or patch a workflow, usage: /workflow supervisor",
        );
        let line = item_line(&item, None, true, 32, TEST_MUTED);
        let text = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<String>();
        assert!(text.chars().count() <= 32, "{text}");
        assert!(text.contains('…'), "{text}");
    }

    #[test]
    fn a_narrow_row_shows_the_matched_name_instead_of_both() {
        let item = PickerItem::with_badge_detail(
            "v4",
            "DeepSeek V4 Pro",
            "unavailable",
            "Together AI, needs a key",
        );
        for (width, row) in [
            (52, "  together-deepseek [unavailable]  Together AI, nee…"),
            (
                65,
                "  DeepSeek V4 Pro (together-deepseek) [unavailable]  Together AI…",
            ),
        ] {
            let line = item_line(&item, Some("together-deepseek"), false, width, TEST_MUTED);
            assert_eq!(line.to_string(), row);
        }
    }

    #[test]
    fn item_line_renders_badge_before_detail() {
        let item =
            PickerItem::with_badge_detail("workflow", "/workflow", "Runtime", "Inspect workflows");
        let line = item_line(&item, None, true, 48, TEST_MUTED);
        let text = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<String>();
        assert!(text.contains("/workflow [Runtime]  Inspect"), "{text}");
    }

    fn grouped_items() -> Vec<PickerItem> {
        vec![
            PickerItem::header("Presets"),
            PickerItem::with_detail("balanced", "Balanced", "preset"),
            PickerItem::header("Anthropic"),
            PickerItem::with_detail("opus", "  claude-opus", "anthropic"),
            PickerItem::with_detail("sonnet", "  claude-sonnet", "anthropic"),
            PickerItem::header("OpenAI"),
            PickerItem::with_detail("gpt", "  gpt-4o", "openai"),
        ]
    }

    #[test]
    fn initial_selection_skips_leading_header() {
        let picker = ListPicker::new(grouped_items());
        // Not the "Presets" header at index 0 — the first real row.
        assert_eq!(picker.selected().unwrap().id, "balanced");
    }

    #[test]
    fn navigation_skips_headers() {
        let mut picker = ListPicker::new(grouped_items());
        assert_eq!(picker.selected().unwrap().id, "balanced");
        picker.move_down(); // skips "Anthropic" header -> claude-opus
        assert_eq!(picker.selected().unwrap().id, "opus");
        picker.move_down();
        assert_eq!(picker.selected().unwrap().id, "sonnet");
        picker.move_down(); // skips "OpenAI" header -> gpt-4o
        assert_eq!(picker.selected().unwrap().id, "gpt");
        picker.move_down(); // clamped at the last selectable row
        assert_eq!(picker.selected().unwrap().id, "gpt");
        // Back up the whole way, still skipping headers.
        picker.move_up();
        assert_eq!(picker.selected().unwrap().id, "sonnet");
        picker.move_up();
        assert_eq!(picker.selected().unwrap().id, "opus");
        picker.move_up();
        assert_eq!(picker.selected().unwrap().id, "balanced");
        picker.move_up();
        assert_eq!(picker.selected().unwrap().id, "balanced");
    }

    #[test]
    fn selected_never_returns_a_header() {
        let picker = ListPicker::new(grouped_items());
        for _ in 0..grouped_items().len() {
            assert!(!picker.selected().unwrap().is_header);
        }
    }

    #[test]
    fn query_drops_headers_from_the_view() {
        let mut picker = ListPicker::new(grouped_items());
        picker.set_query("claude");
        let items = picker.filtered_items();
        assert!(items.iter().all(|item| !item.is_header));
        assert_eq!(items.len(), 2);
        // The flat query matches models across groups.
        assert!(items.iter().any(|item| item.id == "opus"));
        assert!(items.iter().any(|item| item.id == "sonnet"));
    }

    #[test]
    fn snapshot_populated_picker_with_query_and_selection() {
        let items = vec![
            PickerItem::with_detail("opus", "claude-opus", "anthropic, 200k ctx"),
            PickerItem::with_detail("sonnet", "claude-sonnet", "anthropic, 200k ctx"),
            PickerItem::with_detail("gpt4", "gpt-4o", "openai, 128k ctx"),
            PickerItem::with_detail("gemini", "gemini-flash", "google, 1m ctx"),
            PickerItem::new("kimi", "kimi-k2"),
        ];
        let mut picker = ListPicker::new(items);
        picker.set_query("c");
        picker.move_down(); // highlight second match
        let mut terminal = terminal(46, 8);
        terminal
            .draw(|f| picker.render(f, f.area(), "Model", TEST_MUTED))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }

    #[test]
    fn snapshot_badged_command_picker_rows() {
        let items = vec![
            PickerItem::with_badge_detail(
                "model",
                "/model",
                "Runtime",
                "Switch model, list the catalog, or tune runtime settings.",
            ),
            PickerItem::with_badge_detail(
                "review",
                "/review",
                "Workspace",
                "Review the edits the agent applied this turn.",
            ),
            PickerItem::with_badge_detail(
                "debug",
                "/debug",
                "Diagnostics",
                "Show internal runtime state for debugging.",
            ),
        ];
        let mut picker = ListPicker::new(items);
        picker.move_down();
        let mut terminal = terminal(72, 7);
        terminal
            .draw(|f| picker.render(f, f.area(), "Commands (3)", TEST_MUTED))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }
}
