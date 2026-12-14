use ratatui::style::Style;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

pub(crate) const TAB_WIDTH: usize = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct LineNumberGutter {
    number_width: usize,
}

impl LineNumberGutter {
    pub(crate) fn for_line_count(line_count: usize) -> Self {
        Self::for_max_line_number(line_count)
    }

    pub(crate) fn for_max_line_number(max_line_number: usize) -> Self {
        Self {
            number_width: digit_width(max_line_number.max(1)),
        }
    }

    #[cfg(test)]
    pub(crate) fn content_column(self) -> usize {
        self.number_width + 3
    }

    pub(crate) fn format(self, number: Option<usize>) -> String {
        let number = format_number(number, self.number_width);
        format!("{number} \u{2502} ")
    }

    pub(crate) fn span(self, number: Option<usize>, style: Style) -> Span<'static> {
        Span::styled(self.format(number), style)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct DiffLineGutter {
    number_width: usize,
}

impl DiffLineGutter {
    pub(crate) fn for_max_line_number(max_line_number: usize) -> Self {
        Self {
            number_width: digit_width(max_line_number.max(1)),
        }
    }

    #[cfg(test)]
    pub(crate) fn content_column(self) -> usize {
        self.number_width * 2 + 4
    }

    #[cfg(test)]
    pub(crate) fn source_column(self) -> usize {
        self.content_column() + 1
    }

    pub(crate) fn format(self, old: Option<usize>, new: Option<usize>) -> String {
        let old = format_number(old, self.number_width);
        let new = format_number(new, self.number_width);
        format!("{old} {new} \u{2502} ")
    }

    pub(crate) fn span(
        self,
        old: Option<usize>,
        new: Option<usize>,
        style: Style,
    ) -> Span<'static> {
        Span::styled(self.format(old, new), style)
    }
}

pub(crate) fn display_width(s: &str) -> usize {
    UnicodeWidthStr::width(s)
}

pub(crate) fn expand_tabs(s: &str) -> String {
    let mut column = 0;
    expand_tabs_from_column(s, &mut column)
}

pub(crate) fn expand_tabs_in_spans(mut spans: Vec<Span<'static>>) -> Vec<Span<'static>> {
    let mut column = 0;
    for span in &mut spans {
        span.content = expand_tabs_from_column(span.content.as_ref(), &mut column).into();
    }
    spans
}

pub(crate) use burin_tui_util::text::truncate_to_width;

fn expand_tabs_from_column(s: &str, column: &mut usize) -> String {
    if !s.contains('\t') {
        *column += display_width(s);
        return s.to_string();
    }

    let mut out = String::with_capacity(s.len());
    for (index, segment) in s.split('\t').enumerate() {
        if index > 0 {
            let spaces = TAB_WIDTH - (*column % TAB_WIDTH);
            out.push_str(&" ".repeat(spaces));
            *column += spaces;
        }
        out.push_str(segment);
        *column += display_width(segment);
    }
    out
}

fn format_number(number: Option<usize>, width: usize) -> String {
    match number.filter(|n| *n > 0) {
        Some(number) => format!("{number:>width$}"),
        None => " ".repeat(width),
    }
}

fn digit_width(mut number: usize) -> usize {
    let mut width = 1;
    while number >= 10 {
        number /= 10;
        width += 1;
    }
    width
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbered_gutter_width_grows_with_line_count() {
        let small = LineNumberGutter::for_line_count(99);
        assert_eq!(small.format(Some(1)), " 1 \u{2502} ");
        assert_eq!(small.content_column(), 5);

        let large = LineNumberGutter::for_line_count(10_000);
        assert_eq!(large.format(Some(10_000)), "10000 \u{2502} ");
        assert_eq!(large.content_column(), 8);
    }

    #[test]
    fn diff_gutter_formats_old_and_new_columns() {
        let gutter = DiffLineGutter::for_max_line_number(120);
        assert_eq!(gutter.format(Some(9), Some(10)), "  9  10 \u{2502} ");
        assert_eq!(gutter.format(Some(11), None), " 11     \u{2502} ");
        assert_eq!(gutter.format(None, Some(12)), "     12 \u{2502} ");
    }

    #[test]
    fn tabs_expand_from_unicode_display_columns() {
        assert_eq!(expand_tabs("a\tb"), "a   b");
        assert_eq!(expand_tabs("\u{754c}\tb"), "\u{754c}  b");
        assert_eq!(expand_tabs("\u{2714}\u{fe0f}\tb"), "\u{2714}\u{fe0f}  b");
    }

    #[test]
    fn truncate_counts_display_columns() {
        assert_eq!(truncate_to_width("abcdef", 4), "abc\u{2026}");
        assert_eq!(
            truncate_to_width("\u{754c}\u{754c}\u{754c}", 5),
            "\u{754c}\u{754c}\u{2026}"
        );
        assert_eq!(
            truncate_to_width("\u{1f469}\u{200d}\u{1f4bb}abc", 3),
            "\u{1f469}\u{200d}\u{1f4bb}\u{2026}"
        );
    }
}
