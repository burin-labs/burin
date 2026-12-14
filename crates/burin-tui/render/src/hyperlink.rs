//! OSC-8 hyperlink painting for ratatui buffers.
//!
//! ratatui 0.30 filters control characters out of [`Span`] content
//! (`Span::styled_graphemes`), so embedding OSC-8 escapes in span text makes
//! every link render as visible garbage. Control characters still pass through
//! [`Cell::set_symbol`], which is how upstream's own hyperlink example works.
//!
//! This module owns that cell-symbol path: render label text normally, then
//! splice the OSC-8 opener onto the first grapheme cell and the closer onto the
//! last, using [`CellDiffOption::ForcedWidth`] so buffer diffing keeps the
//! visible width (ratatui 0.30.1+, see ratatui#902 / CellDiffOption).

use std::num::NonZeroU16;

use ratatui::buffer::{Buffer, CellDiffOption};
use ratatui::layout::Rect;
use ratatui::text::Text;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

/// A hyperlink anchored to an unwrapped [`Text`] line by display columns.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextHyperlink {
    pub url: String,
    /// Index into [`Text::lines`].
    pub line: usize,
    /// Inclusive display-column start within that line (unicode width).
    pub start_col: usize,
    /// Exclusive display-column end within that line.
    pub end_col: usize,
}

/// Link web and email addresses without interpreting notice text as Markdown.
pub(crate) fn plain_text_links(
    text: &str,
    line: usize,
    prefix_columns: usize,
) -> Vec<TextHyperlink> {
    let mut links = Vec::new();
    let mut offset = 0;
    for chunk in text.split_inclusive(char::is_whitespace) {
        let candidate = chunk.trim_matches(|character: char| {
            character.is_whitespace()
                || matches!(
                    character,
                    '(' | ')' | '[' | ']' | '{' | '}' | '<' | '>' | '"' | '\'' | ',' | ';' | '.'
                )
        });
        if let Ok(url) = url::Url::parse(candidate) {
            if matches!(url.scheme(), "http" | "https" | "mailto") {
                let start = offset + chunk.find(candidate).unwrap_or(0);
                let start_col = prefix_columns + text[..start].width();
                links.push(TextHyperlink {
                    url: url.into(),
                    line,
                    start_col,
                    end_col: start_col + candidate.width(),
                });
            }
        }
        offset += chunk.len();
    }
    links
}

/// OSC-8 opener (`ESC ] 8 ; ; URL ST`) using the BEL-less ST terminator.
pub fn osc8_opener(url: &str, id: Option<&str>) -> String {
    match id {
        Some(id) if !id.is_empty() => format!("\x1b]8;id={id};{url}\x1b\\"),
        _ => format!("\x1b]8;;{url}\x1b\\"),
    }
}

/// OSC-8 closer (`ESC ] 8 ; ; ST`).
pub fn osc8_closer() -> &'static str {
    "\x1b]8;;\x1b\\"
}

/// Paint OSC-8 onto an already-rendered label covering `cells` (one entry per
/// grapheme cell of the visible label, in reading order).
///
/// The opener is spliced into the first cell and the closer into the last
/// (both onto the same cell when the label is a single grapheme). Each spliced
/// cell gets [`CellDiffOption::ForcedWidth`] equal to the grapheme's display
/// width so the escape bytes do not disturb layout or diffing.
pub fn paint_osc8_on_cells(buffer: &mut Buffer, cells: &[(u16, u16)], url: &str) {
    paint_osc8_on_cells_with_id(buffer, cells, url, None);
}

/// Like [`paint_osc8_on_cells`] but groups the link under an optional OSC-8 id.
pub fn paint_osc8_on_cells_with_id(
    buffer: &mut Buffer,
    cells: &[(u16, u16)],
    url: &str,
    id: Option<&str>,
) {
    if cells.is_empty() || url.is_empty() {
        return;
    }
    let opener = osc8_opener(url, id);
    let closer = osc8_closer();
    let last = cells.len() - 1;

    if last == 0 {
        splice_cell(buffer, cells[0], |symbol| {
            format!("{opener}{symbol}{closer}")
        });
        return;
    }

    splice_cell(buffer, cells[0], |symbol| format!("{opener}{symbol}"));
    splice_cell(buffer, cells[last], |symbol| format!("{symbol}{closer}"));
}

fn splice_cell(buffer: &mut Buffer, pos: (u16, u16), rewrite: impl FnOnce(&str) -> String) {
    let Some(cell) = buffer.cell_mut(pos) else {
        return;
    };
    let symbol = cell.symbol().to_string();
    // Preserve the visible grapheme width; fall back to 1 so ForcedWidth is
    // always well-formed even for empty/odd symbols.
    let width = NonZeroU16::new(symbol.width().max(1) as u16).unwrap_or(NonZeroU16::MIN);
    let next = rewrite(&symbol);
    cell.set_symbol(&next);
    cell.set_diff_option(CellDiffOption::ForcedWidth(width));
}

/// After `text` has been rendered into `area` (with optional wrap and vertical
/// scroll), paint each hyperlink onto the cells that display it.
///
/// Placement is resolved by scanning the already-laid-out buffer for each
/// link's label graphemes in document order. That stays correct under
/// Paragraph's word-wrap (and any future wrap tweaks) without re-implementing
/// the layout algorithm. Only links on `visible_lines` (the logical lines the
/// scrolled viewport shows) are placed, so a scrolled-away link never lends
/// its URL to matching plain text on screen. A label that is only partially
/// visible is skipped rather than half-painted.
pub fn paint_text_hyperlinks(
    buffer: &mut Buffer,
    area: Rect,
    text: &Text<'_>,
    links: &[TextHyperlink],
    visible_lines: std::ops::Range<usize>,
) {
    if area.width == 0 || area.height == 0 || links.is_empty() {
        return;
    }

    // Reading-order cursor so duplicate labels bind to successive links.
    let mut cursor = (area.x, area.y);
    for link in links
        .iter()
        .filter(|link| visible_lines.contains(&link.line))
    {
        let Some(line) = text.lines.get(link.line) else {
            continue;
        };
        let label = slice_line_by_display_cols(line, link.start_col, link.end_col);
        if label.is_empty() {
            continue;
        }
        let graphemes: Vec<&str> = label.graphemes(true).collect();
        if let Some(cells) = find_label_cells(buffer, area, &graphemes, cursor) {
            if let Some(&(x, y)) = cells.last() {
                // Continue the scan after this match so the next identical
                // label binds to the next link.
                cursor =
                    next_cell(area, x, y).unwrap_or((area.x, area.y.saturating_add(area.height)));
            }
            paint_osc8_on_cells(buffer, &cells, &link.url);
        }
    }
}

fn slice_line_by_display_cols(
    line: &ratatui::text::Line<'_>,
    start_col: usize,
    end_col: usize,
) -> String {
    if start_col >= end_col {
        return String::new();
    }
    let mut out = String::new();
    let mut col = 0usize;
    for grapheme in line
        .spans
        .iter()
        .flat_map(|span| span.content.graphemes(true))
    {
        let gw = grapheme.width().max(1);
        let grapheme_start = col;
        let grapheme_end = col + gw;
        col = grapheme_end;
        if grapheme_end <= start_col {
            continue;
        }
        if grapheme_start >= end_col {
            break;
        }
        out.push_str(grapheme);
    }
    out
}

/// Walk `area` in reading order from `start`, matching `graphemes` against
/// successive non-empty cell symbols. Wide-glyph spacer cells (empty symbol)
/// are skipped. Returns the cell coordinates of each matched grapheme.
fn find_label_cells(
    buffer: &Buffer,
    area: Rect,
    graphemes: &[&str],
    start: (u16, u16),
) -> Option<Vec<(u16, u16)>> {
    if graphemes.is_empty() {
        return None;
    }
    let right = area.x.saturating_add(area.width);
    let bottom = area.y.saturating_add(area.height);
    let mut x = start.0.max(area.x);
    let mut y = start.1.max(area.y);
    if y >= bottom {
        return None;
    }

    let mut cells = Vec::with_capacity(graphemes.len());
    let mut gi = 0usize;
    while y < bottom {
        while x < right {
            let symbol = buffer[(x, y)].symbol();
            if symbol.is_empty() {
                x = x.saturating_add(1);
                continue;
            }
            if cell_shows_grapheme(symbol, graphemes[gi]) {
                cells.push((x, y));
                gi += 1;
                if gi == graphemes.len() {
                    return Some(cells);
                }
            } else if !cells.is_empty() {
                // Partial match broke — resume one cell after where it began.
                let (sx, sy) = cells[0];
                return find_label_cells(buffer, area, graphemes, next_cell(area, sx, sy)?);
            }
            x = x.saturating_add(1);
        }
        x = area.x;
        y = y.saturating_add(1);
    }
    None
}

fn cell_shows_grapheme(symbol: &str, grapheme: &str) -> bool {
    symbol == grapheme
        // Already-painted cells keep the grapheme beside OSC-8 bytes.
        || (symbol.contains(grapheme) && symbol.contains('\x1b'))
}

fn next_cell(area: Rect, x: u16, y: u16) -> Option<(u16, u16)> {
    let next_x = x.saturating_add(1);
    if next_x < area.x.saturating_add(area.width) {
        return Some((next_x, y));
    }
    let next_y = y.saturating_add(1);
    if next_y < area.y.saturating_add(area.height) {
        return Some((area.x, next_y));
    }
    None
}

/// Peel OSC-8 envelopes out of a plain string so the label can travel as span
/// content and the URL can be painted via cell symbols.
///
/// Recognizes the ST form produced by [`crate::termcaps::osc8`]
/// (`ESC ] 8 ; … ; URL ST label ESC ] 8 ; ; ST`). Returns the plain text and
/// display-column ranges for each peeled link. Strings without OSC-8 are
/// returned unchanged with an empty link list.
pub fn peel_osc8(input: &str) -> (String, Vec<(usize, usize, String)>) {
    let mut plain = String::with_capacity(input.len());
    let mut links = Vec::new();
    let bytes = input.as_bytes();
    let mut i = 0usize;
    let mut col = 0usize;
    while i < bytes.len() {
        if bytes[i] == 0x1b && i + 4 < bytes.len() && &bytes[i..i + 4] == b"\x1b]8;" {
            // ESC ] 8 ; params ; url ST label ESC ] 8 ; ; ST
            let after_intro = i + 4; // past the first ';'
            let Some(params_semi) = input[after_intro..].find(';') else {
                plain.push('\u{1b}');
                i += 1;
                col += 1;
                continue;
            };
            let url_start = after_intro + params_semi + 1;
            let rest = &input[url_start..];
            let Some(st) = rest.find("\x1b\\") else {
                plain.push('\u{1b}');
                i += 1;
                col += 1;
                continue;
            };
            let url = &rest[..st];
            let label_start = url_start + st + 2;
            let label_rest = &input[label_start..];
            let closer = "\x1b]8;;\x1b\\";
            let Some(closer_at) = label_rest.find(closer) else {
                plain.push('\u{1b}');
                i += 1;
                col += 1;
                continue;
            };
            let label = &label_rest[..closer_at];
            let start_col = col;
            plain.push_str(label);
            col += label.width();
            links.push((start_col, col, url.to_string()));
            i = label_start + closer_at + closer.len();
            continue;
        }
        let ch = input[i..].chars().next().unwrap_or('\0');
        plain.push(ch);
        col += ch.width().unwrap_or(0);
        i += ch.len_utf8();
    }
    (plain, links)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::backend::TestBackend;
    use ratatui::text::{Line, Span};
    use ratatui::widgets::{Paragraph, Widget, Wrap};
    use ratatui::Terminal;

    #[test]
    fn paint_splices_opener_and_closer_without_widening_layout() {
        let mut terminal = Terminal::new(TestBackend::new(20, 1)).unwrap();
        let text = Text::from(Line::from(vec![
            Span::raw("See "),
            Span::raw("Burin"),
            Span::raw(" now"),
        ]));
        let links = [TextHyperlink {
            url: "https://burincode.com".into(),
            line: 0,
            start_col: 4,
            end_col: 9,
        }];
        terminal
            .draw(|frame| {
                let area = frame.area();
                Paragraph::new(text.clone()).render(area, frame.buffer_mut());
                paint_text_hyperlinks(frame.buffer_mut(), area, &text, &links, 0..text.lines.len());
            })
            .unwrap();

        let buf = terminal.backend().buffer();
        let first = buf[(4, 0)].symbol();
        let last = buf[(8, 0)].symbol();
        assert!(
            first.starts_with("\x1b]8;;https://burincode.com\x1b\\"),
            "opener missing from first cell: {first:?}"
        );
        assert!(
            first.ends_with('B') || first.contains('B'),
            "first grapheme must remain in the cell: {first:?}"
        );
        assert!(
            last.ends_with("\x1b]8;;\x1b\\"),
            "closer missing from last cell: {last:?}"
        );
        // Layout: "See Burin now" is 13 cells; trailing text must still sit at
        // column 10 — proof the escapes did not consume visible columns.
        assert_eq!(buf[(10, 0)].symbol(), "n");
        assert_eq!(buf[(12, 0)].symbol(), "w");
    }

    #[test]
    fn paint_survives_paragraph_wrap() {
        let mut terminal = Terminal::new(TestBackend::new(10, 3)).unwrap();
        // "See the Burin site" — link on "Burin" starting at col 8.
        let text = Text::from("See the Burin site");
        let links = [TextHyperlink {
            url: "https://example.com".into(),
            line: 0,
            start_col: 8,
            end_col: 13,
        }];
        terminal
            .draw(|frame| {
                let area = frame.area();
                Paragraph::new(text.clone())
                    .wrap(Wrap { trim: false })
                    .render(area, frame.buffer_mut());
                paint_text_hyperlinks(frame.buffer_mut(), area, &text, &links, 0..text.lines.len());
            })
            .unwrap();
        let buf = terminal.backend().buffer();
        // Paragraph word-wraps at width 10: "See the" / "Burin site".
        // 'B' at (0,1) … 'n' at (4,1).
        let b = buf[(0, 1)].symbol();
        assert!(
            b.contains("\x1b]8;;https://example.com"),
            "wrapped first cell should carry opener: {b:?}"
        );
        let n = buf[(4, 1)].symbol();
        assert!(
            n.ends_with("\x1b]8;;\x1b\\"),
            "closer should land on the last visible grapheme of the link: {n:?}"
        );
        assert_eq!(buf[(5, 1)].symbol(), " ");
        assert_eq!(buf[(6, 1)].symbol(), "s");
    }

    #[test]
    fn peel_osc8_round_trips_label_and_url() {
        let embedded = crate::termcaps::osc8("Burin", "https://burincode.com", None);
        let (plain, links) = peel_osc8(&format!("Open {embedded} now"));
        assert_eq!(plain, "Open Burin now");
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].2, "https://burincode.com");
        assert_eq!(&plain[links[0].0..links[0].1], "Burin");
    }

    #[test]
    fn peel_osc8_gives_zero_width_chars_no_column() {
        // A combining acute accent takes no cell: `e\u{301} ` is two columns.
        let embedded = crate::termcaps::osc8("docs", "https://x", None);
        let (_, links) = peel_osc8(&format!("e\u{301} {embedded}"));
        assert_eq!((links[0].0, links[0].1), (2, 6));
    }
}
