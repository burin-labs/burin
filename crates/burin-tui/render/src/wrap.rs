use std::ops::Range;

use ratatui::text::Text;
use ratatui::widgets::{Paragraph, Wrap};

/// Count how many rows `text` occupies when wrapped like the live transcript
/// [`Paragraph`] (`Wrap { trim: false }` / ratatui `WordWrapper`).
///
/// A naïve `display_width.div_ceil(width)` under-counts space-containing lines
/// (JSON pipeline logs, prose), so `max_scroll` could never reach a trailing
/// reply — the harn-linked TUI smoke failure mode after AUTO obs-log spam.
pub(crate) fn wrapped_line_count(text: &Text<'_>, width: u16) -> usize {
    let width = width.max(1);
    Paragraph::new(text.clone())
        .wrap(Wrap { trim: false })
        .line_count(width)
}

/// Logical lines of `text` with at least one wrapped row inside the viewport
/// rows `[scroll, scroll + viewport_rows)`, wrapped as [`wrapped_line_count`].
pub(crate) fn visible_lines(
    text: &Text<'_>,
    width: u16,
    scroll: u16,
    viewport_rows: u16,
) -> Range<usize> {
    let (top, bottom) = (
        usize::from(scroll),
        usize::from(scroll) + usize::from(viewport_rows),
    );
    let (mut row, mut start) = (0, None);
    for (index, line) in text.lines.iter().enumerate() {
        if row >= bottom {
            return start.unwrap_or(index)..index;
        }
        row += wrapped_line_count(&Text::from(line.clone()), width);
        if row > top && start.is_none() {
            start = Some(index);
        }
    }
    start.unwrap_or(text.lines.len())..text.lines.len()
}

pub(crate) fn max_scroll(content_rows: usize, viewport_rows: u16) -> u16 {
    let viewport_rows = usize::from(viewport_rows.max(1));
    let max = content_rows.saturating_sub(viewport_rows);
    u16::try_from(max).unwrap_or(u16::MAX)
}

pub(crate) fn max_scroll_for_text(text: &Text<'_>, width: u16, viewport_rows: u16) -> u16 {
    max_scroll(wrapped_line_count(text, width), viewport_rows)
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_widgets::panel;
    use ratatui::backend::TestBackend;
    use ratatui::text::Line;
    use ratatui::widgets::Padding;
    use ratatui::Terminal;
    use unicode_width::UnicodeWidthChar;

    fn line_display_width(line: &Line<'_>) -> usize {
        line.spans
            .iter()
            .flat_map(|span| span.content.chars())
            .map(|ch| UnicodeWidthChar::width(ch).unwrap_or(0))
            .sum()
    }

    #[test]
    fn word_wrapped_max_scroll_reaches_trailing_marker() {
        let mut lines = Vec::new();
        for i in 0..20 {
            lines.push(Line::from(format!(
                "{{\"ts\":\"t\",\"level\":\"info\",\"msg\":\"AUTO_LANE line {i} tools=30 targets=0\"}}"
            )));
        }
        lines.push(Line::from(""));
        lines.push(Line::from("TUI_SMOKE_REPLY"));
        let text = Text::from(lines);
        let area_w = 60u16;
        let area_h = 14u16;
        let content_width = area_w.saturating_sub(4).max(1);
        let viewport_rows = area_h.saturating_sub(2).max(1);
        let max = max_scroll_for_text(&text, content_width, viewport_rows);

        let mut terminal = Terminal::new(TestBackend::new(area_w, area_h)).unwrap();
        terminal
            .draw(|frame| {
                let paragraph = Paragraph::new(text.clone())
                    .block(panel("").padding(Padding::horizontal(1)))
                    .wrap(Wrap { trim: false })
                    .scroll((max, 0));
                frame.render_widget(paragraph, frame.area());
            })
            .unwrap();
        let mut screen = String::new();
        for y in 0..area_h {
            for x in 0..area_w {
                screen.push_str(terminal.backend().buffer()[(x, y)].symbol());
            }
            screen.push('\n');
        }
        assert!(
            screen.contains("TUI_SMOKE_REPLY"),
            "max_scroll={max} wrapped={}\n{screen}",
            wrapped_line_count(&text, content_width)
        );
    }

    #[test]
    fn hard_wrap_estimate_still_covers_space_free_lines() {
        let text = Text::from(vec![Line::from("abcdefghijklmnopqrstuvwxyz0123456789")]);
        let hard = line_display_width(&text.lines[0]).max(1).div_ceil(10);
        assert_eq!(wrapped_line_count(&text, 10), hard);
    }
}
