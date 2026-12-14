//! Legal caret positions within one line of text (`#5748`).
//!
//! The composer counts columns in **chars** (Unicode scalars) because that is
//! `ratatui-textarea`'s public model. A *caret position* is a different concept: it
//! is a place a user can point at, which means it must sit between two
//! user-perceived characters — grapheme cluster boundaries in the sense of
//! UAX #29. The two coincide for ASCII and diverge everywhere else: a family
//! emoji is five scalars and one character, so scalar column 2 names a spot
//! inside a single glyph that no keystroke should be able to reach.
//!
//! This module is the one place that knows the difference. It takes a line and
//! a scalar column and answers only "which column may the caret occupy",
//! leaving buffer storage and editing to the composer. Keeping the rule here
//! means arrows, deletion, word movement and vertical clamping share one
//! definition instead of each carrying its own idea of a character.
//!
//! The rule is Unicode-general by construction: it delegates to
//! `unicode-segmentation`, so combining marks, ZWJ sequences, regional
//! indicator pairs, Devanagari conjuncts and Hebrew with points are all handled
//! by the same code path, with no per-script or per-emoji branch.

use unicode_segmentation::UnicodeSegmentation;

/// Every legal caret column in `line`, ascending. Always starts at `0` and
/// ends at the line's char length, so a line of `n` chars yields at least
/// `[0, n]` and an empty line yields `[0]`.
fn boundaries(line: &str) -> impl Iterator<Item = usize> + '_ {
    std::iter::once(0).chain(line.graphemes(true).scan(0usize, |column, cluster| {
        *column += cluster.chars().count();
        Some(*column)
    }))
}

/// The legal caret column strictly before `col`, or `None` when `col` is at or
/// before the line start (the caller decides whether that wraps onto the
/// previous line).
pub fn previous(line: &str, col: usize) -> Option<usize> {
    boundaries(line)
        .take_while(|boundary| *boundary < col)
        .last()
}

/// The legal caret column strictly after `col`, or `None` when `col` is at or
/// past the line end (the caller decides whether that wraps onto the next
/// line).
pub fn next(line: &str, col: usize) -> Option<usize> {
    boundaries(line).find(|boundary| *boundary > col)
}

/// The legal caret column at or before `col`. Used to normalize a column that
/// some other mechanism produced — vertical clamping onto a shorter line, or a
/// word-movement primitive that counts scalars — when the caret was travelling
/// leftward.
pub fn snap_back(line: &str, col: usize) -> usize {
    boundaries(line)
        .take_while(|boundary| *boundary <= col)
        .last()
        .unwrap_or(0)
}

/// The legal caret column at or after `col`, for a caret travelling rightward.
/// Clamps to the line end, so a column past the end lands on the end.
pub fn snap_forward(line: &str, col: usize) -> usize {
    boundaries(line)
        .find(|boundary| *boundary >= col)
        .unwrap_or_else(|| line.chars().count())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One scalar per character: every column is legal, and the helpers behave
    /// exactly like `col - 1` / `col + 1`. This is the path ASCII typing takes,
    /// so it must not change.
    #[test]
    fn ascii_columns_are_all_legal() {
        let line = "hello";
        assert_eq!(boundaries(line).collect::<Vec<_>>(), vec![0, 1, 2, 3, 4, 5]);
        assert_eq!(previous(line, 3), Some(2));
        assert_eq!(next(line, 3), Some(4));
        assert_eq!(snap_back(line, 3), 3);
        assert_eq!(snap_forward(line, 3), 3);
    }

    #[test]
    fn line_edges_report_no_neighbour() {
        assert_eq!(previous("hi", 0), None);
        assert_eq!(next("hi", 2), None);
        // An empty line has exactly one caret position.
        assert_eq!(boundaries("").collect::<Vec<_>>(), vec![0]);
        assert_eq!(previous("", 0), None);
        assert_eq!(next("", 0), None);
    }

    /// A combining mark belongs to the character it modifies, so the column
    /// between them is not a caret position.
    #[test]
    fn combining_mark_is_one_character() {
        let line = "cafe\u{0301}";
        assert_eq!(boundaries(line).collect::<Vec<_>>(), vec![0, 1, 2, 3, 5]);
        assert_eq!(previous(line, 5), Some(3));
        assert_eq!(next(line, 3), Some(5));
        // A column that lands inside the cluster normalizes outward in the
        // direction of travel.
        assert_eq!(snap_back(line, 4), 3);
        assert_eq!(snap_forward(line, 4), 5);
    }

    /// The same rule, with no emoji-specific branch, covers ZWJ sequences.
    #[test]
    fn zwj_sequence_is_one_character() {
        let line = "\u{1F468}\u{200D}\u{1F469}";
        assert_eq!(line.chars().count(), 3);
        assert_eq!(boundaries(line).collect::<Vec<_>>(), vec![0, 3]);
        assert_eq!(previous(line, 3), Some(0));
        assert_eq!(next(line, 0), Some(3));
    }

    /// A column past the line end clamps rather than inventing a position.
    #[test]
    fn snapping_past_the_end_clamps_to_the_end() {
        let line = "cafe\u{0301}";
        assert_eq!(snap_forward(line, 99), 5);
        assert_eq!(snap_back(line, 99), 5);
    }
}
