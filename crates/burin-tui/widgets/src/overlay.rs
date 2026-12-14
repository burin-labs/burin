//! Modal/overlay chrome — the Rust analogue of `tui/src/components/modal.tsx`.
//!
//! [`centered_rect`] computes a centered sub-rect (a fraction of the screen),
//! and [`render_modal`] clears that region and paints a rounded, titled border
//! around a caller-supplied body widget. This is the shared shell the TS
//! `Modal` provides for the model/sessions pickers and approval/prompt dialogs;
//! each host still owns its own body + input loop, exactly as the TS modals do.
//!
//! Pure ratatui — no engine/state/harn dependency.

use ratatui::layout::{Constraint, Flex, Layout, Rect};
use ratatui::widgets::{Block, BorderType, Borders, Clear, Padding, Widget};
use ratatui::Frame;

use crate::panel;

/// A centered sub-rect sized to `percent_x` × `percent_y` percent of `area`.
///
/// Percentages are clamped to `0..=100`. The result is centered both
/// horizontally and vertically within `area`, mirroring the centered overlay
/// position the TS `Modal` (`chrome="overlay"`) floats at.
pub fn centered_rect(percent_x: u16, percent_y: u16, area: Rect) -> Rect {
    let pct_x = percent_x.min(100);
    let pct_y = percent_y.min(100);

    let vertical = Layout::vertical([Constraint::Percentage(pct_y)])
        .flex(Flex::Center)
        .split(area);
    Layout::horizontal([Constraint::Percentage(pct_x)])
        .flex(Flex::Center)
        .split(vertical[0])[0]
}

/// Clear `area` and draw a rounded, titled [`panel`] around `body`, rendering
/// `body` inside the border. Use [`centered_rect`] to compute a floating
/// `area`; pass `frame.area()` for a full-screen modal.
///
/// `body` is any ratatui [`Widget`] (a `Paragraph`, `List`, etc.); the modal
/// owns only the chrome, matching the TS `Modal` split where each overlay
/// supplies its own children.
pub fn render_modal<W: Widget>(frame: &mut Frame, area: Rect, title: &str, body: W) {
    // Clear anything underneath so the modal floats over the transcript.
    frame.render_widget(Clear, area);

    let block = panel(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);
    frame.render_widget(body, inner);
}

/// Padded chrome for content-sized modal cards.
pub fn modal_block(title: &str) -> Block<'_> {
    Block::default()
        .title(title)
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .padding(Padding::new(1, 1, 1, 1))
}

/// Center a content-sized card within its available rectangle, clipping only
/// to the available width and height. The four extra rows include border and
/// vertical padding, matching [`modal_block`].
pub fn content_modal_rect(area: Rect, max_width: u16, content_rows: u16) -> Rect {
    let width = area.width.min(max_width);
    let height = area.height.min(content_rows.saturating_add(4));
    Rect {
        x: area.x + (area.width - width) / 2,
        y: area.y + (area.height - height) / 2,
        width,
        height,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_util::test_backend::terminal;
    use ratatui::text::Line;
    use ratatui::widgets::Paragraph;

    #[test]
    fn content_modal_rect_centers_and_matches_the_padded_body() {
        let outer = Rect::new(10, 20, 100, 50);
        let card = content_modal_rect(outer, 60, 8);
        assert_eq!(card, Rect::new(30, 39, 60, 12));
        assert_eq!(modal_block("Title").inner(card), Rect::new(32, 41, 56, 8));
        assert_eq!(
            content_modal_rect(Rect::new(0, 0, 6, 5), 60, 100),
            Rect::new(0, 0, 6, 5)
        );
    }

    #[test]
    fn centered_rect_is_centered_and_sized() {
        let area = Rect::new(0, 0, 100, 40);
        let rect = centered_rect(50, 50, area);
        assert_eq!(rect.width, 50);
        assert_eq!(rect.height, 20);
        // Centered: equal margins on each axis.
        assert_eq!(rect.x, 25);
        assert_eq!(rect.y, 10);
        assert_eq!(rect.x + rect.width, area.width - 25);
        assert_eq!(rect.y + rect.height, area.height - 10);
    }

    #[test]
    fn centered_rect_full_size_fills_area() {
        let area = Rect::new(0, 0, 80, 24);
        let rect = centered_rect(100, 100, area);
        assert_eq!(rect, area);
    }

    #[test]
    fn centered_rect_clamps_overflowing_percent() {
        let area = Rect::new(0, 0, 80, 24);
        // >100% is clamped to 100%, so identical to a full-size rect.
        assert_eq!(centered_rect(200, 150, area), area);
    }

    #[test]
    fn centered_rect_respects_nonzero_origin() {
        let area = Rect::new(10, 5, 80, 20);
        let rect = centered_rect(50, 50, area);
        assert_eq!(rect.width, 40);
        assert_eq!(rect.height, 10);
        assert_eq!(rect.x, 10 + 20);
        assert_eq!(rect.y, 5 + 5);
    }

    #[test]
    fn snapshot_modal() {
        let mut terminal = terminal(40, 10);
        terminal
            .draw(|f| {
                let area = centered_rect(80, 70, f.area());
                let body = Paragraph::new(vec![
                    Line::from("Resume conversation?"),
                    Line::from(""),
                    Line::from("[Enter] yes, [Esc] no"),
                ]);
                render_modal(f, area, "Confirm", body);
            })
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }
}
