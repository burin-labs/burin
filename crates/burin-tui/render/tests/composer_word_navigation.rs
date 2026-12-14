//! Word-navigation regressions for the prompt composer (#5351).
//!
//! Option/Alt+arrow word movement resolves to [`Composer::move_word_left`] /
//! [`Composer::move_word_right`], which delegate to `ratatui-textarea`. That
//! implementation is char-indexed today, so multibyte text is safe — but
//! nothing asserted it. These cases pin the property so a future switch to a
//! byte-indexed implementation fails loudly instead of landing the caret
//! mid-scalar.
//!
//! They live outside `src/composer.rs` because that module is already at its
//! file-length ratchet cap; the behavior under test is public API, so an
//! integration test exercises the same owning interface.

use burin_tui_render::composer::Composer;

fn type_str(c: &mut Composer, s: &str) {
    for ch in s.chars() {
        c.insert_char(ch);
    }
}

/// The cursor column where `needle` starts, counted the way the editor counts
/// columns (chars, not bytes). Deriving the expectation from the text keeps
/// these cases readable instead of asserting magic offsets.
fn char_col_of(haystack: &str, needle: &str) -> usize {
    let byte = haystack.find(needle).expect("needle present in haystack");
    haystack[..byte].chars().count()
}

/// 2-byte accented Latin, 3-byte CJK, and a 4-byte emoji in one buffer.
const MIXED: &str = "héllo wörld 日本語 テスト 🚀";

#[test]
fn word_left_is_utf8_safe_across_multibyte_text() {
    let mut c = Composer::new();
    type_str(&mut c, MIXED);
    assert_eq!(c.cursor(), (0, MIXED.chars().count()));

    for word in ["🚀", "テスト", "日本語", "wörld", "héllo"] {
        c.move_word_left();
        assert_eq!(
            c.cursor(),
            (0, char_col_of(MIXED, word)),
            "landing on {word}"
        );
    }
    // Already at the buffer start: another step stays put rather than
    // underflowing.
    c.move_word_left();
    assert_eq!(c.cursor(), (0, 0));
    // The buffer itself is untouched by pure movement.
    assert_eq!(c.text(), MIXED);
}

#[test]
fn word_right_is_utf8_safe_across_multibyte_text() {
    let mut c = Composer::new();
    type_str(&mut c, MIXED);
    c.move_home();
    assert_eq!(c.cursor(), (0, 0));

    for word in ["wörld", "日本語", "テスト", "🚀"] {
        c.move_word_right();
        assert_eq!(
            c.cursor(),
            (0, char_col_of(MIXED, word)),
            "landing on {word}"
        );
    }
    // At the last word: stepping forward settles at the end of the buffer
    // instead of running past it.
    c.move_word_right();
    assert_eq!(c.cursor(), (0, MIXED.chars().count()));
    assert_eq!(c.text(), MIXED);
}

/// Stepping back from *inside* a multibyte word lands on that word's start,
/// not on a byte offset that happens to fall mid-character.
#[test]
fn word_left_from_inside_a_multibyte_word_lands_on_its_start() {
    let text = "αβγ δεζ";
    let mut c = Composer::new();
    type_str(&mut c, text);
    c.move_left(); // inside "δεζ", one char from the end
    c.move_word_left();
    assert_eq!(c.cursor(), (0, char_col_of(text, "δεζ")));
    c.move_word_left();
    assert_eq!(c.cursor(), (0, 0));
}
