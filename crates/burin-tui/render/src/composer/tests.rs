use super::*;
use crate::test_support::config;
use burin_tui_util::test_backend::terminal;
use ratatui::backend::TestBackend;
use ratatui::Terminal;

fn type_str(c: &mut Composer, s: &str) {
    for ch in s.chars() {
        c.insert_char(ch);
    }
}

#[test]
fn suggested_text_can_be_submitted_unchanged() {
    let mut c = Composer::new();
    let suggestion = "Read the résumé.\nExplain it plainly.";
    c.set_suggested_text(suggestion);
    assert_eq!(c.take(), suggestion);
    assert!(c.is_empty());
}

#[test]
fn typing_a_command_replaces_suggested_text() {
    let mut c = Composer::new();
    c.set_suggested_text("Read the résumé.\nExplain it plainly.");
    type_str(&mut c, "/login");
    assert_eq!(c.text(), "/login");
    assert!(c.slash_trigger());
}

#[test]
fn pasting_a_command_replaces_suggested_text() {
    let mut c = Composer::new();
    c.set_suggested_text("Read the résumé.\nExplain it plainly.");
    c.insert_str("/login");
    assert_eq!(c.text(), "/login");
    assert!(c.slash_trigger());
}

#[test]
fn insert_char_advances_cursor() {
    let mut c = Composer::new();
    type_str(&mut c, "abc");
    assert_eq!(c.text(), "abc");
    assert_eq!(c.cursor(), (0, 3));
}

#[test]
fn insert_char_at_cursor_midline() {
    let mut c = Composer::new();
    type_str(&mut c, "ac");
    c.move_left(); // between a and c
    c.insert_char('b');
    assert_eq!(c.text(), "abc");
    assert_eq!(c.cursor(), (0, 2));
}

#[test]
fn insert_multibyte_char_uses_char_offsets() {
    let mut c = Composer::new();
    type_str(&mut c, "naïve");
    assert_eq!(c.cursor(), (0, 5));
    c.move_left();
    c.insert_char('X');
    assert_eq!(c.text(), "naïvXe");
}

#[test]
fn render_cursor_uses_display_width_for_wide_glyphs() {
    let mut c = Composer::new();
    type_str(&mut c, "a界b");
    c.move_left(); // cursor sits after the wide CJK glyph

    let mut terminal = terminal(24, 4);
    let mut pos = None;
    terminal
        .draw(|f| {
            pos = c.render(f, f.area(), "placeholder", true, &config());
        })
        .unwrap();

    // Border inner x=1, prompt gutter is 2 cells, and "a界" is 3 cells.
    assert_eq!(pos, Some(Position::new(6, 1)));
}

#[test]
fn newline_splits_line_and_moves_cursor() {
    let mut c = Composer::new();
    type_str(&mut c, "abcd");
    c.move_left();
    c.move_left();
    c.newline();
    assert_eq!(c.lines(), &["ab".to_string(), "cd".to_string()]);
    assert_eq!(c.cursor(), (1, 0));
}

#[test]
fn backspace_removes_char() {
    let mut c = Composer::new();
    type_str(&mut c, "abc");
    c.backspace();
    assert_eq!(c.text(), "ab");
    assert_eq!(c.cursor(), (0, 2));
}

#[test]
fn backspace_at_col0_joins_lines() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    type_str(&mut c, "cd");
    c.move_home();
    c.backspace();
    assert_eq!(c.text(), "abcd");
    assert_eq!(c.cursor(), (0, 2));
}

#[test]
fn backspace_at_origin_is_noop() {
    let mut c = Composer::new();
    c.backspace();
    assert!(c.is_empty());
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn delete_removes_forward_char() {
    let mut c = Composer::new();
    type_str(&mut c, "abc");
    c.move_home();
    c.delete();
    assert_eq!(c.text(), "bc");
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn delete_at_eol_pulls_next_line_up() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    type_str(&mut c, "cd");
    c.move_up();
    c.move_end();
    c.delete();
    assert_eq!(c.text(), "abcd");
}

#[test]
fn delete_at_eob_is_noop() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.delete();
    assert_eq!(c.text(), "ab");
}

#[test]
fn delete_word_before_removes_trailing_word_and_spaces() {
    let mut c = Composer::new();
    type_str(&mut c, "foo bar baz");
    c.delete_word_before(); // cursor at end -> removes "baz"
    assert_eq!(c.text(), "foo bar ");
    assert_eq!(c.cursor(), (0, 8));
    c.delete_word_before(); // removes the trailing space + "bar"
    assert_eq!(c.text(), "foo ");
    assert_eq!(c.cursor(), (0, 4));
}

#[test]
fn delete_word_before_is_whitespace_delimited() {
    let mut c = Composer::new();
    // Punctuation is not a word boundary for Ctrl+W: the whole run back to
    // the previous whitespace goes.
    type_str(&mut c, "run src/main.rs");
    c.delete_word_before();
    assert_eq!(c.text(), "run ");
    assert_eq!(c.cursor(), (0, 4));
}

#[test]
fn delete_word_before_midline_keeps_tail() {
    let mut c = Composer::new();
    type_str(&mut c, "alpha beta");
    c.move_word_left(); // caret at start of "beta" (col 6)
    c.delete_word_before(); // removes "alpha " before the caret
    assert_eq!(c.text(), "beta");
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn delete_word_before_at_col0_is_noop() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    c.delete_word_before(); // at (1,0): must not join lines
    assert_eq!(c.lines(), &["ab".to_string(), String::new()]);
    assert_eq!(c.cursor(), (1, 0));
}

#[test]
fn delete_to_line_start_kills_line_head() {
    let mut c = Composer::new();
    type_str(&mut c, "hello world");
    c.move_word_left(); // caret before "world" (col 6)
    c.delete_to_line_start();
    assert_eq!(c.text(), "world");
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn delete_to_line_start_at_col0_is_noop() {
    let mut c = Composer::new();
    type_str(&mut c, "x");
    c.move_home();
    c.delete_to_line_start();
    assert_eq!(c.text(), "x");
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn cursor_left_right_wrap_lines() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    type_str(&mut c, "cd");
    // at (1, 2)
    c.move_left(); // (1,1)
    c.move_left(); // (1,0)
    c.move_left(); // wraps to end of line 0 -> (0,2)
    assert_eq!(c.cursor(), (0, 2));
    c.move_right(); // wraps to start of line 1 -> (1,0)
    assert_eq!(c.cursor(), (1, 0));
}

#[test]
fn cursor_up_down_clamp_column() {
    let mut c = Composer::new();
    type_str(&mut c, "abcd");
    c.newline();
    type_str(&mut c, "x");
    // on line 1 at col 1; move up to line 0 keeps col 1 (line0 is longer)
    c.move_up();
    assert_eq!(c.cursor(), (0, 1));
    // go to end of line0 then down -> clamp to line1 length (1)
    c.move_end();
    assert_eq!(c.cursor(), (0, 4));
    c.move_down();
    assert_eq!(c.cursor(), (1, 1));
}

#[test]
fn move_up_at_top_goes_home() {
    let mut c = Composer::new();
    type_str(&mut c, "abc");
    c.move_up();
    assert_eq!(c.cursor(), (0, 0));
}

#[test]
fn move_down_at_bottom_goes_end() {
    let mut c = Composer::new();
    type_str(&mut c, "abc");
    c.move_home();
    c.move_down();
    assert_eq!(c.cursor(), (0, 3));
}

#[test]
fn home_and_end() {
    let mut c = Composer::new();
    type_str(&mut c, "hello");
    c.move_home();
    assert_eq!(c.cursor(), (0, 0));
    c.move_end();
    assert_eq!(c.cursor(), (0, 5));
}

#[test]
fn word_left_skips_whitespace_then_word() {
    let mut c = Composer::new();
    type_str(&mut c, "foo bar baz");
    // cursor at end (col 11)
    c.move_word_left(); // -> start of "baz" (col 8)
    assert_eq!(c.cursor(), (0, 8));
    c.move_word_left(); // -> start of "bar" (col 4)
    assert_eq!(c.cursor(), (0, 4));
}

#[test]
fn word_right_skips_whitespace_then_word() {
    let mut c = Composer::new();
    type_str(&mut c, "foo bar baz");
    c.move_home();
    c.move_word_right(); // -> start of "bar" (col 4)
    assert_eq!(c.cursor(), (0, 4));
    c.move_word_right(); // -> start of "baz" (col 8)
    assert_eq!(c.cursor(), (0, 8));
}

#[test]
fn word_left_wraps_at_col0() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    type_str(&mut c, "cd");
    c.move_home(); // (1,0)
    c.move_word_left(); // wraps to end of line0
    assert_eq!(c.cursor(), (0, 2));
}

#[test]
fn word_right_wraps_at_eol() {
    let mut c = Composer::new();
    type_str(&mut c, "ab");
    c.newline();
    type_str(&mut c, "cd");
    c.move_up();
    c.move_end(); // (0,2)
    c.move_word_right(); // wraps to start of line1
    assert_eq!(c.cursor(), (1, 0));
}

#[test]
fn undo_and_redo_restore_text_edits() {
    let mut c = Composer::new();
    c.insert_str("hello");
    c.insert_char('!');
    assert_eq!(c.text(), "hello!");
    c.undo();
    assert_eq!(c.text(), "hello");
    c.redo();
    assert_eq!(c.text(), "hello!");
}

#[test]
fn insert_str_small_paste_is_literal() {
    let mut c = Composer::new();
    c.insert_str("hello world");
    assert_eq!(c.text(), "hello world");
    assert!(c.pastes().is_empty());
}

#[test]
fn insert_str_multiline_threads_cursor() {
    let mut c = Composer::new();
    type_str(&mut c, "[]");
    c.move_left();
    c.insert_str("a\nb\nc");
    assert_eq!(
        c.lines(),
        &["[a".to_string(), "b".to_string(), "c]".to_string()]
    );
    assert_eq!(c.cursor(), (2, 1));
}

#[test]
fn paste_coalesces_over_line_threshold() {
    let mut c = Composer::new();
    // 4 lines, threshold 3 -> coalesce.
    let big = "l1\nl2\nl3\nl4";
    c.insert_str_with_threshold(big, 3);
    assert_eq!(c.pastes().len(), 1);
    let chip = &c.pastes()[0];
    assert_eq!(chip.full_text, big);
    assert_eq!(chip.line_count, 4);
    assert_eq!(chip.id, "pb-1");
    // The buffer holds only the compact label, not the payload.
    assert_eq!(c.text(), chip.label());
    assert_eq!(c.text(), "[ pasted #pb-1: 4 lines, 11 B ]");
}

#[test]
fn paste_coalesces_over_byte_threshold() {
    let mut c = Composer::new();
    let big = "x".repeat(LARGE_PASTE_THRESHOLD_BYTES);
    c.insert_str(&big);
    assert_eq!(c.pastes().len(), 1);
    assert_eq!(c.pastes()[0].byte_len, LARGE_PASTE_THRESHOLD_BYTES);
    // One line, so the line bound wouldn't have fired — byte bound did.
    assert_eq!(c.pastes()[0].line_count, 1);
}

#[test]
fn paste_just_under_threshold_is_literal() {
    let mut c = Composer::new();
    // 999 lines, threshold default 1000, well under 32 KiB.
    let lines: Vec<String> = (0..999).map(|n| n.to_string()).collect();
    let text = lines.join("\n");
    c.insert_str(&text);
    assert!(c.pastes().is_empty());
    assert_eq!(c.lines().len(), 999);
}

#[test]
fn paste_chip_label_format() {
    let chip = PasteChip {
        id: "pb-7".into(),
        full_text: String::new(),
        byte_len: 2048,
        line_count: 1200,
    };
    assert_eq!(chip.label(), "[ pasted #pb-7: 1200 lines, 2.0 KB ]");
}

#[test]
fn slash_trigger_single_line_no_space() {
    let mut c = Composer::new();
    type_str(&mut c, "/help");
    assert!(c.slash_trigger());
}

#[test]
fn slash_trigger_false_with_space() {
    let mut c = Composer::new();
    type_str(&mut c, "/mcp list");
    assert!(!c.slash_trigger());
}

#[test]
fn slash_trigger_false_when_multiline() {
    let mut c = Composer::new();
    type_str(&mut c, "/help");
    c.newline();
    assert!(!c.slash_trigger());
}

#[test]
fn slash_trigger_false_without_leading_slash() {
    let mut c = Composer::new();
    type_str(&mut c, "hi /there");
    assert!(!c.slash_trigger());
}

#[test]
fn mentions_detects_anchored_at() {
    let mut c = Composer::new();
    type_str(&mut c, "see @src/lib.rs and @docs/x.md");
    let m = c.mentions();
    assert_eq!(m.len(), 2);
    assert_eq!(
        m[0],
        MentionSpan {
            row: 0,
            start: 4,
            end: 15
        }
    );
    assert_eq!(
        m[1],
        MentionSpan {
            row: 0,
            start: 20,
            end: 30
        }
    );
}

#[test]
fn mentions_ignores_email_like_at() {
    let mut c = Composer::new();
    type_str(&mut c, "ping me@example.com");
    assert!(c.mentions().is_empty());
}

#[test]
fn mentions_across_lines() {
    let mut c = Composer::new();
    type_str(&mut c, "@a");
    c.newline();
    type_str(&mut c, "x @b");
    let m = c.mentions();
    assert_eq!(m.len(), 2);
    assert_eq!(m[0].row, 0);
    assert_eq!(m[1].row, 1);
    assert_eq!(m[1].start, 2);
}

#[test]
fn active_mention_uses_cursor_query() {
    let mut c = Composer::new();
    type_str(&mut c, "see @src/lib.rs");
    assert_eq!(
        c.active_mention(),
        Some(ActiveMention {
            span: MentionSpan {
                row: 0,
                start: 4,
                end: 15
            },
            query: "src/lib.rs".to_string()
        })
    );
    c.move_left();
    c.move_left();
    assert_eq!(
        c.active_mention().map(|mention| mention.query),
        Some("src/lib.".to_string())
    );
}

#[test]
fn insert_file_mention_replaces_active_span() {
    let mut c = Composer::new();
    type_str(&mut c, "read @src/ma");
    let active = c.active_mention().expect("mention");
    c.insert_file_mention(
        active.span,
        "src/main.rs",
        "/repo/src/main.rs",
        false,
        Some(42),
    );
    assert_eq!(c.text(), "read [ src/main.rs ] ");
    assert_eq!(c.file_mentions().len(), 1);
    let chip = &c.file_mentions()[0];
    assert_eq!(chip.id, "fm-1");
    assert_eq!(chip.label(), "[ src/main.rs ]");
    assert_eq!(chip.absolute_path, "/repo/src/main.rs");
    assert_eq!(c.cursor(), (0, 21));
}

#[test]
fn directory_file_mention_keeps_trailing_slash() {
    let mut c = Composer::new();
    type_str(&mut c, "@src");
    let active = c.active_mention().expect("mention");
    c.insert_file_mention(active.span, "src", "/repo/src", true, None);
    assert_eq!(c.text(), "[ src/ ] ");
    assert!(c.file_mentions()[0].is_dir);
    assert_eq!(c.file_mentions()[0].relative_path, "src/");
}

#[test]
fn take_returns_text_and_clears() {
    let mut c = Composer::new();
    type_str(&mut c, "ship it");
    let out = c.take();
    assert_eq!(out, "ship it");
    assert!(c.is_empty());
    assert_eq!(c.cursor(), (0, 0));
    assert!(c.pastes().is_empty());
    assert!(c.file_mentions().is_empty());
}

#[test]
fn take_inlines_paste_label_and_clears_pastes() {
    let mut c = Composer::new();
    c.insert_str_with_threshold("a\nb\nc\nd", 2);
    let label = c.pastes()[0].label();
    let out = c.take();
    assert_eq!(out, label);
    assert!(c.pastes().is_empty());
}

#[test]
fn clear_keeps_paste_counter_monotonic() {
    let mut c = Composer::new();
    c.insert_str_with_threshold("a\nb\nc", 2);
    assert_eq!(c.pastes()[0].id, "pb-1");
    c.clear();
    c.insert_str_with_threshold("d\ne\nf", 2);
    // counter not reset across clear -> id keeps climbing
    assert_eq!(c.pastes()[0].id, "pb-2");
}

#[test]
fn attach_image_tracks_metadata_and_strip() {
    let mut c = Composer::new();
    assert_eq!(c.image_strip_rows(), 0);
    let id = c.attach_image("image/png", "QUJD", 3, "clipboard");
    assert_eq!(id, "img-1");
    assert_eq!(c.images().len(), 1);
    assert_eq!(c.images()[0].mime_type, "image/png");
    assert_eq!(c.images()[0].data_base64, "QUJD");
    assert_eq!(c.image_strip_rows(), 1);
    assert_eq!(c.image_strip_label(), "\u{1f4ce} 1 image attached (3 B)");

    c.attach_image("image/jpeg", "Zm9v", 3, "shot.jpg");
    assert_eq!(c.images().len(), 2);
    assert_eq!(c.image_strip_label(), "\u{1f4ce} 2 images attached (6 B)");
}

#[test]
fn clear_and_take_drop_attached_images() {
    let mut c = Composer::new();
    c.attach_image("image/png", "QUJD", 3, "clipboard");
    type_str(&mut c, "hi");
    let out = c.take();
    assert_eq!(out, "hi");
    assert!(c.images().is_empty());

    c.attach_image("image/png", "QUJD", 3, "clipboard");
    c.clear_images();
    assert!(c.images().is_empty());
    // image_counter is not reset across clears -> ids keep climbing.
    let id = c.attach_image("image/png", "QUJD", 3, "clipboard");
    assert_eq!(id, "img-3");
}

// --- Snapshot tests (insta + TestBackend) ---

fn draw_composer(c: &Composer, placeholder: &str, w: u16, h: u16) -> Terminal<TestBackend> {
    let mut terminal = terminal(w, h);
    terminal
        .draw(|f| {
            let _ = c.render(f, f.area(), placeholder, true, &config());
        })
        .unwrap();
    terminal
}

#[test]
fn render_reports_cursor_position() {
    let mut c = Composer::new();
    type_str(&mut c, "hi");
    let mut terminal = terminal(30, 3);
    let mut pos = None;
    terminal
        .draw(|f| {
            pos = c.render(f, f.area(), "placeholder", true, &config());
        })
        .unwrap();
    // inner.x = 1 (border), gutter 2, col 2 -> x = 5; inner.y = 1.
    assert_eq!(pos, Some(Position::new(5, 1)));
}

#[test]
fn wrap_char_bounds_splits_by_cell_width() {
    assert_eq!(
        Composer::wrap_char_bounds("abcdef", 3),
        vec![(0, 3), (3, 6)]
    );
    // A short line fits in one chunk.
    assert_eq!(Composer::wrap_char_bounds("hi", 10), vec![(0, 2)]);
    // Empty line still yields one (empty) display row.
    assert_eq!(Composer::wrap_char_bounds("", 4), vec![(0, 0)]);
    // Zero width degrades to one unbroken chunk.
    assert_eq!(Composer::wrap_char_bounds("ab", 0), vec![(0, 2)]);
    // A wide glyph is never split: it starts a fresh chunk when it would
    // overflow the current one.
    assert_eq!(
        Composer::wrap_char_bounds("a界b", 2),
        vec![(0, 1), (1, 2), (2, 3)]
    );
}

#[test]
fn wrap_char_bounds_prefers_whitespace_boundaries() {
    assert_eq!(
        Composer::wrap_char_bounds("alpha beta gamma", 8),
        vec![(0, 6), (6, 11), (11, 16)]
    );
    // A single long token still hard-wraps, because there is no useful word
    // boundary inside the row.
    assert_eq!(
        Composer::wrap_char_bounds("superlongtoken", 5),
        vec![(0, 5), (5, 10), (10, 14)]
    );
}

#[test]
fn wrapped_row_count_grows_with_long_line() {
    let mut c = Composer::new();
    type_str(&mut c, &"x".repeat(50));
    // A 15-cell box leaves 10 text cells (border, "> " gutter, caret column):
    // 50 chars -> 5 display rows.
    assert_eq!(c.wrapped_row_count(15), 5);
    // An empty buffer still occupies one row.
    assert_eq!(Composer::new().wrapped_row_count(15), 1);
    // Explicit newlines add on top of wrapping.
    c.newline();
    type_str(&mut c, &"y".repeat(5));
    assert_eq!(c.wrapped_row_count(15), 6);
}

#[test]
fn render_wraps_long_single_line_and_maps_cursor() {
    let mut c = Composer::new();
    type_str(&mut c, "abcdefghijklmnop"); // 16 chars, cursor at end
                                          // Interior width 12, less the 2-cell gutter and the 1-cell right pad,
                                          // leaves text width 9, so this wraps into two rows.
    let mut terminal = terminal(14, 4);
    let mut pos = None;
    terminal
        .draw(|f| {
            pos = c.render(f, f.area(), "placeholder", true, &config());
        })
        .unwrap();
    let rendered = terminal.backend().to_string();
    // Both wrapped halves are visible (nothing clipped at the right edge).
    assert!(rendered.contains("abcdefghi"));
    assert!(rendered.contains("jklmnop"));
    // Caret sits on the second display row, after the 7 trailing chars:
    // text_x = 1 (border) + 2 (gutter) = 3, + 7 cells = 10; row 2.
    assert_eq!(pos, Some(Position::new(10, 2)));
}

/// bc#8756. Typing used to run flush to the right border, so at the last
/// column the block cursor landed on top of the character just typed and hid
/// it. The falsifier is positional, not visual: fill the row exactly, and the
/// caret must sit on a column that holds no text and is not the border.
#[test]
fn the_caret_always_has_a_cell_of_its_own_before_the_border() {
    for width in [14u16, 20, 41, 80] {
        let mut c = Composer::new();
        // Interior is `width - 2` (borders); text width is that less the
        // 2-cell gutter and the reserved right column.
        let text_width = usize::from(width - 2 - 3);
        type_str(&mut c, &"x".repeat(text_width));
        let mut terminal = terminal(width, 3);
        let mut pos = None;
        terminal
            .draw(|f| {
                pos = c.render(f, f.area(), "placeholder", true, &config());
            })
            .unwrap();
        let pos = pos.expect("cursor");
        // One cell past the last character...
        assert_eq!(
            pos.x,
            1 + 2 + text_width as u16,
            "caret must be one cell past the text at width {width}"
        );
        // ...and still strictly inside the box, never on the right border.
        assert!(
            pos.x < width - 1,
            "caret at {} must stay inside the right border at width {width}",
            pos.x
        );
        // The cell the caret occupies holds no character.
        let buffer = terminal.backend().buffer();
        assert_eq!(
            buffer[(pos.x, pos.y)].symbol(),
            " ",
            "caret must not overlap a character at width {width}"
        );
    }
}

#[test]
fn render_scrolls_to_keep_caret_visible() {
    let mut c = Composer::new();
    // 40 chars wrapped to text width 9 (interior 12, less the 2-cell gutter
    // and the reserved right column) -> 5 rows, but the box only shows 2.
    type_str(&mut c, &"abcdefghij".repeat(4));
    let mut terminal = terminal(14, 4); // inner height 2 text rows
    let mut pos = None;
    terminal
        .draw(|f| {
            pos = c.render(f, f.area(), "placeholder", true, &config());
        })
        .unwrap();
    let pos = pos.expect("cursor");
    // The caret stays within the box interior (rows 1..=2 here).
    assert!(pos.y <= 2);
    // The last wrapped rows are scrolled into view; the first is scrolled off.
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("hijabcdef"),
        "the fourth wrapped row must be on screen:\n{rendered}"
    );
    assert!(
        // `abcdefghi` is the first wrapped row and appears in no other row.
        !rendered.contains("abcdefghi"),
        "the first wrapped row must be scrolled off:\n{rendered}"
    );
}

#[test]
fn snapshot_empty_with_placeholder() {
    let c = Composer::new();
    let terminal = draw_composer(&c, "Type a task…", 44, 3);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_multiline_with_cursor() {
    let mut c = Composer::new();
    type_str(&mut c, "fix the parser");
    c.newline();
    type_str(&mut c, "then run tests");
    c.move_up();
    c.move_home();
    c.move_word_right();
    let terminal = draw_composer(&c, "Type a task…", 44, 5);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn masked_render_hides_buffer_text() {
    let mut c = Composer::new();
    type_str(&mut c, "sk-hidden-secret");
    let mut terminal = terminal(44, 3);
    terminal
        .draw(|f| {
            let _ = c.render_masked(f, f.area(), "Enter credential", &config());
        })
        .unwrap();
    let rendered = terminal.backend().to_string();
    assert!(!rendered.contains("sk-hidden-secret"));
    assert!(rendered.contains("****************"));
}

#[test]
fn snapshot_coalesced_large_paste() {
    let mut c = Composer::new();
    type_str(&mut c, "here: ");
    let big: String = (0..1500)
        .map(|n| format!("log line {n}"))
        .collect::<Vec<_>>()
        .join("\n");
    c.insert_str(&big);
    let terminal = draw_composer(&c, "Type a task…", 60, 3);
    insta::assert_snapshot!(terminal.backend());
}
