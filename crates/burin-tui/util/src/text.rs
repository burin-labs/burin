//! Small text helpers shared across TUI surfaces.

/// Truncate `s` to at most `width` terminal cells, ending in `…` when it had
/// to cut. Measures display width per grapheme, so wide (CJK, emoji) text and
/// combining sequences never overflow or split. The one truncation rule every
/// TUI surface shares.
pub fn truncate_to_width(s: &str, width: usize) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    use unicode_width::UnicodeWidthStr;
    if s.width() <= width {
        return s.to_string();
    }
    if width == 0 {
        return String::new();
    }
    let mut out = String::new();
    let mut used = 0;
    for grapheme in s.graphemes(true) {
        used += grapheme.width();
        if used > width - 1 {
            break;
        }
        out.push_str(grapheme);
    }
    out.push('\u{2026}');
    out
}

/// First non-empty visual line of `text`, trimmed. Returns `""` when the input
/// is empty or whitespace-only. Used to derive single-line previews (overlay
/// rows, changelog summaries) from multi-line bodies without re-pasting the
/// `lines().next().unwrap_or("").trim()` idiom at each call site.
pub fn first_line(text: &str) -> &str {
    text.lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("")
}

/// Collapse a multi-line blob into a single compact preview line: take the first
/// non-empty line, squash internal whitespace runs, and trim. Used wherever a
/// ratatui `Line` would otherwise paste embedded `\n` into one visual row and
/// look "squished" (tool summaries, notices, status chips).
pub fn compact_preview_line(text: &str) -> String {
    let line = first_line(text);
    if line.is_empty() {
        return String::new();
    }
    squash_horizontal_whitespace(line)
}

/// Keep the first `max_lines` real lines of a tool-result blob for a compact
/// transcript preview, preserving line breaks so numbered source (`N\\tcode`)
/// stays readable. Leading blank lines are skipped; each kept line keeps its
/// own indentation and is clipped to `max_chars_per_line`.
///
/// Indentation is signal, not noise: a code excerpt, a diff, or command output
/// printed flush-left has lost its nesting and reads as a different program
/// than the one on disk. Each tab becomes a single space so a numbered gutter
/// (`N\\tcode`) stays tight while the code's own leading spaces survive
/// verbatim; tab-indented source keeps its nesting proportionally rather than
/// exactly.
///
/// This is the tool-result preview owner for burin#5349: callers must not
/// re-collapse the returned string into a single newline-stripped line before
/// rendering, or line numbers glue back onto code.
pub fn compact_preview_lines(text: &str, max_lines: usize, max_chars_per_line: usize) -> String {
    if max_lines == 0 {
        return String::new();
    }
    let mut kept: Vec<String> = Vec::with_capacity(max_lines);
    for raw in text.lines() {
        let line = preserve_indentation(raw);
        if line.is_empty() && kept.is_empty() {
            continue;
        }
        kept.push(truncate_chars(&line, max_chars_per_line));
        if kept.len() >= max_lines {
            break;
        }
    }
    // Drop trailing blanks introduced by a whitespace-only final source line.
    while kept.last().is_some_and(|line| line.is_empty()) {
        kept.pop();
    }
    kept.join("\n")
}

/// Normalize one preview line without flattening it: tabs become single
/// spaces, other whitespace is kept where it sits, and only trailing
/// whitespace is trimmed.
fn preserve_indentation(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    for ch in line.chars() {
        match ch {
            '\t' => out.push(' '),
            ch if ch.is_whitespace() && ch != ' ' => out.push(' '),
            ch => out.push(ch),
        }
    }
    out.trim_end().to_string()
}

fn squash_horizontal_whitespace(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut prev_space = false;
    for ch in line.chars() {
        if ch.is_whitespace() {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    out.trim().to_string()
}

fn truncate_chars(value: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    if value.chars().count() > max_chars {
        let head: String = value.chars().take(max_chars.saturating_sub(1)).collect();
        format!("{head}…")
    } else {
        value.to_string()
    }
}

/// Remove ANSI escape sequences (CSI, OSC, C1) from subprocess output before it
/// is rendered into command notices. The state machine is `vte`'s, via
/// `strip-ansi-escapes`.
pub fn strip_ansi(input: &str) -> String {
    String::from_utf8_lossy(&strip_ansi_escapes::strip(input)).into_owned()
}

/// Quote one argument for a POSIX shell command line. NUL cannot appear in an
/// argv, so it is dropped rather than failing the display string.
pub fn shell_quote(value: &str) -> String {
    let cleaned = value.replace('\0', "");
    shlex::try_quote(&cleaned)
        .map(std::borrow::Cow::into_owned)
        .unwrap_or(cleaned)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn returns_trimmed_first_line() {
        assert_eq!(first_line("  hello  \nworld"), "hello");
        assert_eq!(first_line("only line"), "only line");
        assert_eq!(first_line("\n  \n  error: x\nmore"), "error: x");
    }

    #[test]
    fn empty_and_blank_inputs_yield_empty() {
        assert_eq!(first_line(""), "");
        assert_eq!(first_line("\n\n"), "");
    }

    #[test]
    fn compact_preview_line_collapses_whitespace_and_drops_later_lines() {
        assert_eq!(
            compact_preview_line(
                "fatal: unable to access 'https://github.com/x'\n\nFull output: /tmp/out"
            ),
            "fatal: unable to access 'https://github.com/x'"
        );
        assert_eq!(compact_preview_line("  a \t  b  \n c"), "a b");
        assert_eq!(compact_preview_line(""), "");
    }

    #[test]
    fn compact_preview_lines_preserves_numbered_source_breaks() {
        let numbered = "1\tfn main() {\n2\t    println!(\"hi\");\n3\t}\n4\t// more";
        let preview = compact_preview_lines(numbered, 3, 160);
        assert_eq!(preview, "1 fn main() {\n2     println!(\"hi\");\n3 }");
        assert!(
            preview.contains('\n'),
            "preview must keep line breaks so gutters stay aligned: {preview:?}"
        );
        assert!(
            !preview.contains("1 fn main() {2"),
            "line gutters must not glue onto the next source line: {preview:?}"
        );
    }

    /// Indentation is what tells a reader how deeply nested an excerpt is.
    /// A preview that prints every line flush-left shows a different program
    /// than the one on disk.
    #[test]
    fn compact_preview_lines_keeps_source_indentation() {
        let nested = "fn outer() {\n    if ready {\n        commit();\n    }\n}";
        let preview = compact_preview_lines(nested, 5, 160);
        assert_eq!(
            preview,
            "fn outer() {\n    if ready {\n        commit();\n    }\n}"
        );
    }

    #[test]
    fn compact_preview_lines_skips_leading_blanks_and_clips_width() {
        assert_eq!(
            compact_preview_lines("\n\n  alpha  \nbeta\n", 2, 160),
            "  alpha\nbeta"
        );
        assert_eq!(compact_preview_lines("abcdef", 1, 4), "abc…");
        assert_eq!(compact_preview_lines("only", 0, 160), "");
    }

    #[test]
    fn shell_quote_leaves_safe_words_and_quotes_the_rest() {
        assert_eq!(shell_quote("src/main.rs"), "src/main.rs");
        assert_eq!(shell_quote("frontend app"), "'frontend app'");
        let quoted = shell_quote("it's $HOME");
        assert_eq!(shlex::split(&quoted), Some(vec!["it's $HOME".to_string()]));
    }

    #[test]
    fn strip_ansi_removes_color_sequences() {
        assert_eq!(
            strip_ansi("\u{1b}[1;36m>>> start\u{1b}[0m\n"),
            ">>> start\n"
        );
    }

    #[test]
    fn strip_ansi_ends_csi_on_any_final_byte_and_drops_osc() {
        assert_eq!(strip_ansi("\u{1b}[200~paste\u{1b}[201~"), "paste");
        assert_eq!(
            strip_ansi("see \u{1b}]8;;https://x.test\u{7}docs\u{1b}]8;;\u{1b}\\ now"),
            "see docs now"
        );
    }
}
