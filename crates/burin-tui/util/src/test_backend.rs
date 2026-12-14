//! ratatui [`TestBackend`] helpers for snapshot tests.
//!
//! Several render/widget crates create a fixed-size [`TestBackend`], draw into
//! it, and snapshot the resulting buffer. These helpers collapse the shared
//! boilerplate. Gated behind the `test-backend` feature so crates that only use
//! the JSON/path helpers do not pull ratatui.
//!
//! [`TestBackend`]: ratatui::backend::TestBackend

use ratatui::backend::TestBackend;
use ratatui::text::Text;
use ratatui::widgets::Paragraph;
use ratatui::Terminal;

/// Build a fixed-size [`TestBackend`] terminal.
///
/// Replaces the `Terminal::new(TestBackend::new(w, h)).unwrap()` line that
/// appears in every snapshot test. The caller drives `draw` and then snapshots
/// `terminal.backend()`.
pub fn terminal(width: u16, height: u16) -> Terminal<TestBackend> {
    Terminal::new(TestBackend::new(width, height)).expect("TestBackend terminal init")
}

/// Render a [`Text`] into a fixed-size [`TestBackend`] as a [`Paragraph`] and
/// return the terminal so callers can snapshot its backend buffer.
///
/// This is the exact helper that was duplicated in `render::markdown` and
/// `render::tool_call`.
pub fn render_text(text: Text<'static>, width: u16, height: u16) -> Terminal<TestBackend> {
    let mut term = terminal(width, height);
    term.draw(|frame| {
        frame.render_widget(Paragraph::new(text), frame.area());
    })
    .expect("draw paragraph into TestBackend");
    term
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terminal_has_requested_size() {
        let term = terminal(20, 4);
        let area = term.backend().buffer().area;
        assert_eq!((area.width, area.height), (20, 4));
    }

    #[test]
    fn render_text_draws_content() {
        let term = render_text(Text::raw("hi"), 10, 1);
        let buffer = term.backend().buffer();
        let row: String = (0..2).map(|x| buffer[(x, 0)].symbol()).collect();
        assert_eq!(row, "hi");
    }
}
