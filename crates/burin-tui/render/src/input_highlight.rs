//! Styling for the composer's input line: the leading slash-command token and
//! the plain text around it.
//!
//! Split out of [`crate::composer`] so the highlight seam (which spans the
//! app-supplied match state from bc#4838 and the chunk-wrapping render loop)
//! has one focused owner. The composer's render loop calls
//! [`styled_input_chunk`] per wrapped chunk; everything here is pure.

use ratatui::style::Style;
use ratatui::text::Span;

/// Collect the chars of `text` in `[start, end)` (char offsets, matching the
/// composer's cursor model) into an owned `String`.
pub(crate) fn slice_chars(text: &str, start: usize, end: usize) -> String {
    text.chars()
        .skip(start)
        .take(end.saturating_sub(start))
        .collect()
}

/// Char offset one past the end of the leading `/token` of `text`, or `None`
/// when the line does not start with `/`.
pub(crate) fn leading_slash_token_end(text: &str) -> Option<usize> {
    if !text.starts_with('/') {
        return None;
    }
    Some(
        text.chars()
            .position(char::is_whitespace)
            .unwrap_or_else(|| text.chars().count()),
    )
}

/// Style the wrapped chunk `[start, end)` of the logical line `text`: the
/// leading `/token` (if any) gets `slash_style`, everything else `text_style`.
pub(crate) fn styled_input_chunk(
    text: &str,
    start: usize,
    end: usize,
    text_style: Style,
    slash_style: Style,
) -> Vec<Span<'static>> {
    let Some(token_end) = leading_slash_token_end(text) else {
        return vec![Span::styled(slice_chars(text, start, end), text_style)];
    };
    if end <= token_end {
        return vec![Span::styled(slice_chars(text, start, end), slash_style)];
    }
    if start >= token_end {
        return vec![Span::styled(slice_chars(text, start, end), text_style)];
    }
    vec![
        Span::styled(slice_chars(text, start, token_end), slash_style),
        Span::styled(slice_chars(text, token_end, end), text_style),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::composer::Composer;
    use crate::test_support::config;
    use burin_tui_util::test_backend::terminal;
    use ratatui::style::Modifier;

    fn type_str(c: &mut Composer, s: &str) {
        for ch in s.chars() {
            c.insert_char(ch);
        }
    }

    #[test]
    fn styled_input_chunk_highlights_leading_slash_token_after_arguments_start() {
        let text_style = Style::default().fg(config().palette.text);
        let slash_style = Style::default()
            .fg(config().palette.accent)
            .add_modifier(Modifier::BOLD);
        let spans = styled_input_chunk("/feedback ", 0, 10, text_style, slash_style);
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[0].content, "/feedback");
        assert_eq!(spans[0].style, slash_style);
        assert_eq!(spans[1].content, " ");
        assert_eq!(spans[1].style, text_style);
    }

    /// bc#4838: the leading slash token wears the valid-command color only when
    /// the app reports a match; an unknown command is painted in the danger
    /// color so it is visually distinct from a real command while typing.
    #[test]
    fn leading_slash_token_color_reflects_match_state() {
        let cfg = config();
        let accent = cfg.palette.accent;
        let danger = cfg.palette.danger;
        assert_ne!(
            accent, danger,
            "test needs distinct accent/danger colors to be meaningful"
        );

        let slash_fg = |slash_command_known: bool| {
            let mut c = Composer::new();
            type_str(&mut c, "/nope");
            let mut terminal = terminal(30, 3);
            terminal
                .draw(|f| {
                    let _ = c.render(f, f.area(), "placeholder", slash_command_known, &cfg);
                })
                .unwrap();
            // Border inner.x = 1, prompt gutter = 2 cells, so the `/` sits at
            // x = 3 on the first interior row (y = 1).
            let buffer = terminal.backend().buffer().clone();
            assert_eq!(
                buffer[(3, 1)].symbol(),
                "/",
                "expected the slash token here"
            );
            buffer[(3, 1)].fg
        };

        assert_eq!(
            slash_fg(true),
            accent,
            "a known command should use the valid-command color"
        );
        assert_eq!(
            slash_fg(false),
            danger,
            "an unknown command should use the danger color, not the command color"
        );
    }

    #[test]
    fn leading_slash_command_reports_token_after_arguments() {
        let mut c = Composer::new();
        type_str(&mut c, "/feedback hello there");
        assert_eq!(c.leading_slash_command().as_deref(), Some("/feedback"));

        let mut bare = Composer::new();
        type_str(&mut bare, "/comp");
        assert_eq!(bare.leading_slash_command().as_deref(), Some("/comp"));

        let mut plain = Composer::new();
        type_str(&mut plain, "hello");
        assert_eq!(plain.leading_slash_command(), None);
    }
}
