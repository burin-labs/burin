//! GFM pipe-table layout (`#1375`). Cells arrive as a stream of `TableCell`
//! runs; we collect their plain text into rows, then lay out an aligned,
//! box-drawn grid at `TagEnd::Table` once every column width is known.

use pulldown_cmark::Alignment;
use ratatui::text::{Line, Span};

use crate::gutter::{display_width, truncate_to_width};

use super::style::{dim_chrome, GUTTER};
use super::Renderer;

/// Accumulated table layout. Cells arrive as a stream of `TableCell` runs; we
/// collect their plain text into rows, then lay out an aligned grid at
/// `TagEnd::Table` once every cell width is known.
pub(super) struct TableState {
    /// Per-column alignment from `Tag::Table(alignments)`.
    pub(super) alignments: Vec<Alignment>,
    /// The header row cells (filled while inside `TableHead`).
    pub(super) header: Vec<String>,
    /// Body rows; each is a vector of cell strings.
    pub(super) rows: Vec<Vec<String>>,
    /// Whether the current row being filled is the header row.
    pub(super) in_header: bool,
    /// The row currently being assembled (one entry per `TableCell`).
    pub(super) current: Vec<String>,
    /// Text accumulating into the current cell (inline events folded to plain).
    pub(super) cell: String,
}

impl TableState {
    pub(super) fn new(alignments: Vec<Alignment>) -> Self {
        Self {
            alignments,
            header: Vec::new(),
            rows: Vec::new(),
            in_header: false,
            current: Vec::new(),
            cell: String::new(),
        }
    }
}

/// Max display width a single table column may occupy before truncation. Keeps
/// a wide cell from blowing out the panel; long cells get an ellipsis. Chosen so
/// a handful of columns still fit a typical transcript panel width.
pub(super) const MAX_COL_WIDTH: usize = 32;

/// Lay out a parsed [`TableState`] as an aligned, box-drawn grid:
///
/// ```text
/// │ Name  │ Status │
/// │───────┼────────│
/// │ build │ ok     │
/// ```
///
/// Column widths are the max cell display width (capped at [`MAX_COL_WIDTH`]);
/// each cell is padded/truncated per its column [`Alignment`]. Borders are dim
/// (matching the blockquote gutter); cell text uses the default style.
pub(super) fn emit_table(r: &mut Renderer, table: &TableState) {
    let col_count = table
        .header
        .len()
        .max(table.rows.iter().map(Vec::len).max().unwrap_or(0));
    if col_count == 0 {
        return;
    }

    // Compute each column's display width from its widest cell (header + body),
    // capped so one column can't dominate the panel.
    let mut widths = vec![0usize; col_count];
    let mut consider = |cells: &[String]| {
        for (i, c) in cells.iter().enumerate() {
            if i < col_count {
                widths[i] = widths[i].max(display_width(c).min(MAX_COL_WIDTH));
            }
        }
    };
    consider(&table.header);
    for row in &table.rows {
        consider(row);
    }
    // A column with no content still needs a minimum width to render a border.
    for w in widths.iter_mut() {
        *w = (*w).max(1);
    }

    let align =
        |i: usize| -> Alignment { table.alignments.get(i).copied().unwrap_or(Alignment::None) };

    // Header row, then the separator, then the body rows.
    if !table.header.is_empty() {
        r.lines
            .push(grid_line(r, &table.header, &widths, col_count, align));
    }
    r.lines.push(separator_line(r, &widths));
    for row in &table.rows {
        r.lines.push(grid_line(r, row, &widths, col_count, align));
    }
}

/// Pad-or-truncate `cell` to exactly `width` columns under `alignment`. A cell
/// longer than `width` is truncated with a trailing `…`.
fn fit_cell(cell: &str, width: usize, alignment: Alignment) -> String {
    let len = display_width(cell);
    if len > width {
        // `truncate_to_width` reserves one column for the trailing `…`. When the
        // last grapheme that would fit is wide (e.g. CJK, width 2) it can't share
        // that boundary, so the truncated string can be *narrower* than `width`.
        // Right-pad it back up to `width` so the column borders stay aligned.
        let truncated = truncate_to_width(cell, width);
        let pad = width.saturating_sub(display_width(&truncated));
        return format!("{truncated}{}", " ".repeat(pad));
    }
    let pad = width - len;
    match alignment {
        Alignment::Right => format!("{}{}", " ".repeat(pad), cell),
        Alignment::Center => {
            let left = pad / 2;
            let right = pad - left;
            format!("{}{}{}", " ".repeat(left), cell, " ".repeat(right))
        }
        // Left and None both left-align.
        _ => format!("{}{}", cell, " ".repeat(pad)),
    }
}

/// Build one bordered grid row: `│ cell │ cell │` with each cell fit to its
/// column width. Borders are dim; cell text uses the default style.
fn grid_line(
    r: &Renderer,
    cells: &[String],
    widths: &[usize],
    col_count: usize,
    align: impl Fn(usize) -> Alignment,
) -> Line<'static> {
    let mut spans = r.block_prefix();
    spans.push(Span::styled(GUTTER, dim_chrome()));
    let empty = String::new();
    for (i, width) in widths.iter().enumerate().take(col_count) {
        let cell = cells.get(i).unwrap_or(&empty);
        spans.push(Span::raw(fit_cell(cell, *width, align(i))));
        spans.push(Span::styled(" \u{2502} ", dim_chrome()));
    }
    Line::from(spans)
}

/// Build the dim header separator row: `│─────┼─────│` sized to the columns.
fn separator_line(r: &Renderer, widths: &[usize]) -> Line<'static> {
    let mut bar = String::from("\u{2502}");
    for (i, w) in widths.iter().enumerate() {
        // Each column reserves `w` plus the two padding spaces around the cell.
        bar.push_str(&"\u{2500}".repeat(w + 2));
        if i + 1 < widths.len() {
            bar.push('\u{253c}'); // ┼ column junction
        }
    }
    bar.push('\u{2502}');
    let mut spans = r.block_prefix();
    spans.push(Span::styled(bar, dim_chrome()));
    Line::from(spans)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fit_cell_pads_short_cells_to_exact_width() {
        assert_eq!(fit_cell("ab", 5, Alignment::Left), "ab   ");
        assert_eq!(fit_cell("ab", 5, Alignment::Right), "   ab");
        assert_eq!(fit_cell("ab", 5, Alignment::Center), " ab  ");
    }

    #[test]
    fn fit_cell_truncates_ascii_to_exact_width() {
        let out = fit_cell("abcdef", 4, Alignment::Left);
        assert_eq!(out, "abc\u{2026}");
        assert_eq!(display_width(&out), 4);
    }

    #[test]
    fn fit_cell_truncation_on_wide_glyph_boundary_stays_exact_width() {
        // Each CJK glyph is 2 columns wide. Truncating "界界界界" (width 8) to
        // width 4 leaves room for one glyph (2) + the ellipsis (1) = 3 columns,
        // so the cell must be right-padded back to exactly 4 or the table's
        // right borders drift left for that row.
        let out = fit_cell("\u{754c}\u{754c}\u{754c}\u{754c}", 4, Alignment::Left);
        assert_eq!(out, "\u{754c}\u{2026} ");
        assert_eq!(display_width(&out), 4);
    }

    #[test]
    fn fit_cell_every_truncation_fills_its_column() {
        // Regression guard: across a range of widths and wide/narrow mixes, a
        // truncated cell always occupies exactly `width` display columns.
        let samples = [
            "\u{754c}\u{754c}\u{754c}\u{754c}",
            "a\u{754c}b\u{754c}c",
            "abcdefgh",
        ];
        for cell in samples {
            for width in 1..=8 {
                if display_width(cell) <= width {
                    continue;
                }
                let out = fit_cell(cell, width, Alignment::Left);
                assert_eq!(
                    display_width(&out),
                    width,
                    "fit_cell({cell:?}, {width}) = {out:?} has wrong width"
                );
            }
        }
    }
}
