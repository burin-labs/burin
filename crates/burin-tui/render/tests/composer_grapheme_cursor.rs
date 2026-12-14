//! Grapheme-cluster cursor contract for the prompt composer (#5748).
//!
//! The composer's columns are char (Unicode scalar) offsets because that is
//! `ratatui-textarea`'s model, but a *caret position* is a product concept: it must
//! sit between two user-perceived characters. Those two are not the same thing.
//! A family emoji is three scalars and one grapheme cluster, so a caret at
//! scalar offset 2 is inside a single visible glyph — not a position a user can
//! mean.
//!
//! These cases pin the property that every caret position the composer can
//! reach through movement or deletion is a grapheme-cluster boundary of the
//! line it is on, and that one keypress crosses exactly one cluster. The rule
//! is Unicode-general on purpose: the fixtures span combining marks, ZWJ
//! sequences, regional-indicator pairs, skin-tone modifiers, CJK, Devanagari,
//! and right-to-left Hebrew, because a fix that special-cases emoji would be
//! wrong for every other script.
//!
//! `composer_word_navigation.rs` pins word movement over the same kind of text;
//! these extend it to the per-character moves and to deletion, which inherits
//! the same model.

use burin_tui_render::composer::Composer;
use unicode_segmentation::UnicodeSegmentation;

fn composer_with(text: &str) -> Composer {
    let mut composer = Composer::new();
    composer.insert_str(text);
    composer
}

/// Char-offset of every grapheme-cluster boundary in `line`, including 0 and
/// the end. These are exactly the caret positions a user can mean.
fn cluster_boundaries(line: &str) -> Vec<usize> {
    let mut boundaries = vec![0usize];
    let mut chars = 0usize;
    for cluster in line.graphemes(true) {
        chars += cluster.chars().count();
        boundaries.push(chars);
    }
    boundaries
}

/// Every fixture is one line of text plus the count of user-perceived
/// characters in it. The count is written out rather than derived so a
/// segmentation-behavior change shows up as a failing fixture, not as a
/// silently-adjusted expectation.
struct Fixture {
    /// What the user typed.
    text: &'static str,
    /// Why this text is here — named so a failure says which script broke.
    script: &'static str,
    /// User-perceived characters (grapheme clusters).
    clusters: usize,
}

/// One row per Unicode property that breaks a scalar-indexed caret.
fn fixtures() -> Vec<Fixture> {
    vec![
        Fixture {
            // U+0065 U+0301: base letter plus combining acute.
            text: "cafe\u{0301}",
            script: "Latin with a combining mark",
            clusters: 4,
        },
        Fixture {
            // U+1F468 ZWJ U+1F469 ZWJ U+1F467: one family glyph, 5 scalars.
            text: "hi \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} ok",
            script: "ZWJ emoji sequence",
            clusters: 7,
        },
        Fixture {
            // Regional-indicator pair: one flag, 2 scalars.
            text: "\u{1F1FA}\u{1F1F8} flag",
            script: "regional-indicator flag pair",
            clusters: 6,
        },
        Fixture {
            // U+1F44D U+1F3FD: thumbs up plus skin-tone modifier.
            text: "\u{1F44D}\u{1F3FD} nice",
            script: "emoji with skin-tone modifier",
            clusters: 6,
        },
        Fixture {
            text: "日本語 テスト",
            script: "CJK wide characters",
            clusters: 7,
        },
        Fixture {
            // क + ् + ष + ि : one orthographic cluster from 4 scalars.
            text: "\u{0915}\u{094D}\u{0937}\u{093F} x",
            script: "Devanagari conjunct with a dependent vowel",
            clusters: 3,
        },
        Fixture {
            // Hebrew with niqqud: each consonant carries combining points, and
            // the script is right-to-left, so visual order differs from logical
            // order. Caret positions are logical, and must still be boundaries.
            text: "\u{05E9}\u{05C1}\u{05B8}\u{05DC}\u{05D5}\u{05B9}\u{05DD}",
            script: "right-to-left Hebrew with combining points",
            clusters: 4,
        },
    ]
}

/// Walking Left from the end of the line must visit every cluster boundary,
/// in order, and land on nothing else. On a scalar-indexed caret this fails on
/// the first multi-scalar cluster: the caret stops *inside* the glyph.
#[test]
fn move_left_walks_cluster_boundaries_only() {
    for fixture in fixtures() {
        let mut composer = composer_with(fixture.text);
        let boundaries = cluster_boundaries(fixture.text);
        assert_eq!(
            boundaries.len() - 1,
            fixture.clusters,
            "{}: fixture cluster count is stale",
            fixture.script
        );

        // Start at end-of-line; walk back one press per cluster.
        let mut visited = vec![composer.cursor().1];
        for _ in 0..fixture.clusters {
            composer.move_left();
            visited.push(composer.cursor().1);
        }

        let mut expected: Vec<usize> = boundaries.clone();
        expected.reverse();
        assert_eq!(
            visited, expected,
            "{}: Left must cross exactly one user-perceived character per press",
            fixture.script
        );
        // One press per cluster must be enough to reach column 0.
        assert_eq!(
            composer.cursor().1,
            0,
            "{}: {} presses of Left must reach the line start",
            fixture.script,
            fixture.clusters
        );
    }
}

/// The mirror property for Right, from column 0 forward.
#[test]
fn move_right_walks_cluster_boundaries_only() {
    for fixture in fixtures() {
        let mut composer = composer_with(fixture.text);
        composer.move_home();
        let boundaries = cluster_boundaries(fixture.text);

        let mut visited = vec![composer.cursor().1];
        for _ in 0..fixture.clusters {
            composer.move_right();
            visited.push(composer.cursor().1);
        }

        assert_eq!(
            visited, boundaries,
            "{}: Right must cross exactly one user-perceived character per press",
            fixture.script
        );
    }
}

/// Backspace deletes one whole user-perceived character. A scalar-indexed
/// delete leaves a partial cluster behind, which renders as a different glyph
/// (a lone ZWJ, a bare combining mark, half a flag) rather than removing the
/// character the user saw.
#[test]
fn backspace_deletes_one_whole_cluster() {
    for fixture in fixtures() {
        let mut composer = composer_with(fixture.text);
        let clusters: Vec<&str> = fixture.text.graphemes(true).collect();

        for remaining in (0..clusters.len()).rev() {
            composer.backspace();
            let expected: String = clusters[..remaining].concat();
            assert_eq!(
                composer.text(),
                expected,
                "{}: backspace must remove exactly one user-perceived character",
                fixture.script
            );
        }
        assert_eq!(composer.text(), "", "{}: buffer must empty", fixture.script);
    }
}

/// Forward delete is the same model read the other way: from column 0, each
/// press removes the first user-perceived character.
#[test]
fn delete_removes_one_whole_cluster() {
    for fixture in fixtures() {
        let mut composer = composer_with(fixture.text);
        composer.move_home();
        let clusters: Vec<&str> = fixture.text.graphemes(true).collect();

        for consumed in 1..=clusters.len() {
            composer.delete();
            let expected: String = clusters[consumed..].concat();
            assert_eq!(
                composer.text(),
                expected,
                "{}: delete must remove exactly one user-perceived character",
                fixture.script
            );
            assert_eq!(
                composer.cursor().1,
                0,
                "{}: forward delete must not move the caret",
                fixture.script
            );
        }
    }
}

/// Backspace immediately after Left must delete the character the caret just
/// crossed. This is the composition the two operations are actually used in,
/// and it is where a half-fixed model (arrows grapheme-aware, deletion not)
/// would corrupt the buffer worse than today.
#[test]
fn left_then_backspace_removes_the_character_the_caret_crossed() {
    for fixture in fixtures() {
        let clusters: Vec<&str> = fixture.text.graphemes(true).collect();
        if clusters.len() < 2 {
            continue;
        }
        let mut composer = composer_with(fixture.text);
        composer.move_left();
        composer.backspace();

        let mut expected: Vec<&str> = clusters.clone();
        expected.remove(clusters.len() - 2);
        assert_eq!(
            composer.text(),
            expected.concat(),
            "{}: Left then Backspace must remove the second-to-last character",
            fixture.script
        );
    }
}

/// Vertical movement clamps the column to the shorter line, which is where a
/// scalar column can land inside a cluster even when the horizontal moves are
/// correct. The caret must be snapped back to a boundary.
#[test]
fn vertical_movement_lands_on_a_cluster_boundary() {
    for fixture in fixtures() {
        let mut composer = Composer::new();
        // A long ASCII line above a short multibyte one: moving down from a
        // far-right column clamps into the middle of the shorter line.
        composer.insert_str(&"x".repeat(fixture.text.chars().count() + 4));
        composer.newline();
        composer.insert_str(fixture.text);

        let boundaries = cluster_boundaries(fixture.text);
        for start_col in 0..=fixture.text.chars().count() + 4 {
            // Row 0 is ASCII, so a cluster step and a char step coincide there
            // and this reaches an exact column without a test-only setter.
            composer.move_up();
            composer.move_home();
            for _ in 0..start_col {
                composer.move_right();
            }
            assert_eq!(composer.cursor(), (0, start_col));
            composer.move_down();
            let (row, col) = composer.cursor();
            assert_eq!(row, 1, "{}: move_down must land on row 1", fixture.script);
            assert!(
                boundaries.contains(&col),
                "{}: clamping from column {start_col} landed the caret at column {col}, \
                 which is inside a user-perceived character (boundaries: {boundaries:?})",
                fixture.script
            );
        }
    }
}
