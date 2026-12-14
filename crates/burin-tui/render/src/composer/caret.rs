//! Caret movement and deletion for the prompt composer (`#5748`).
//!
//! Split out of the composer proper because it is one coherent slice of
//! behavior: every operation here answers "where does the caret go" or "what
//! does one press remove", and every one of them takes its column from
//! [`crate::text_cursor`] so a caret can never come to rest inside a
//! user-perceived character.
//!
//! A child module rather than a sibling, so it can reach the composer's
//! private editor without widening that field's visibility.

use ratatui_textarea::CursorMove;

use super::Composer;
use crate::text_cursor;

impl Composer {
    /// Split the current line at the cursor (Enter / Shift+Enter newline). The
    /// tail moves to a fresh line below and the cursor lands at its start.
    pub fn newline(&mut self) {
        self.editor.insert_newline();
    }

    /// Delete the user-perceived character before the cursor, whole. At column
    /// 0 it joins the current line onto the previous one (cursor lands at the
    /// join point). No-op at origin.
    ///
    /// A multi-scalar cluster is removed as one edit so it is also undone as
    /// one, and so a half-deleted cluster (a bare combining mark, a lone ZWJ,
    /// half a flag) can never reach the buffer.
    pub fn backspace(&mut self) {
        let (row, col) = self.cursor();
        let start = text_cursor::previous(&self.lines()[row], col);
        match start {
            Some(start) if col - start > 1 => {
                self.move_cursor_to(row, start);
                let _ = self.editor.delete_str(col - start);
            }
            _ => {
                let _ = self.editor.delete_char();
            }
        }
    }

    /// Delete the user-perceived character at the cursor (forward delete),
    /// whole. At end-of-line it pulls the next line up. No-op at end-of-buffer.
    pub fn delete(&mut self) {
        let (row, col) = self.cursor();
        let end = text_cursor::next(&self.lines()[row], col);
        match end {
            Some(end) if end - col > 1 => {
                let _ = self.editor.delete_str(end - col);
            }
            _ => {
                let _ = self.editor.delete_next_char();
            }
        }
    }

    /// Delete the whitespace-delimited word before the cursor (readline
    /// `unix-word-rubout` / iTerm Ctrl+W): first any run of whitespace
    /// immediately before the caret, then the run of non-whitespace before that,
    /// as one edit. Scoped to the current line — at column 0 it is a no-op (it
    /// never joins onto the previous line). The caret lands where the deleted run
    /// began.
    pub fn delete_word_before(&mut self) {
        let (row, col) = self.cursor();
        if col == 0 {
            return;
        }
        let chars: Vec<char> = self.lines()[row].chars().collect();
        let mut start = col;
        while start > 0 && chars[start - 1].is_whitespace() {
            start -= 1;
        }
        while start > 0 && !chars[start - 1].is_whitespace() {
            start -= 1;
        }
        // The scan counts scalars, so pull the landing column back onto a
        // legal caret position before deleting from it.
        let start = text_cursor::snap_back(&self.lines()[row], start);
        let count = col - start;
        if count > 0 {
            self.move_cursor_to(row, start);
            let _ = self.editor.delete_str(count);
        }
    }

    /// Delete from the start of the current line up to the cursor (readline
    /// Ctrl+U line-kill). Scoped to the current line; the caret lands at column
    /// 0. No-op when already at column 0.
    pub fn delete_to_line_start(&mut self) {
        let (row, col) = self.cursor();
        if col == 0 {
            return;
        }
        self.move_cursor_to(row, 0);
        let _ = self.editor.delete_str(col);
    }

    // --- Cursor movement ---

    /// Move left one user-perceived character. At column 0 it wraps to the end
    /// of the line above.
    pub fn move_left(&mut self) {
        let (row, col) = self.cursor();
        let target = text_cursor::previous(&self.lines()[row], col);
        match target {
            Some(target) if col - target > 1 => self.move_cursor_to(row, target),
            // One scalar away, or at the line start where the editor's own
            // move wraps onto the line above.
            _ => self.editor.move_cursor(CursorMove::Back),
        }
    }

    /// Move right one user-perceived character. At end-of-line it wraps to the
    /// start of the line below.
    pub fn move_right(&mut self) {
        let (row, col) = self.cursor();
        let target = text_cursor::next(&self.lines()[row], col);
        match target {
            Some(target) if target - col > 1 => self.move_cursor_to(row, target),
            _ => self.editor.move_cursor(CursorMove::Forward),
        }
    }

    /// Move up one line, clamping the column to the shorter line.
    pub fn move_up(&mut self) {
        if self.cursor().0 == 0 {
            self.move_home();
        } else {
            self.editor.move_cursor(CursorMove::Up);
            self.snap_caret_back();
        }
    }

    /// Move down one line, clamping the column to the shorter line.
    pub fn move_down(&mut self) {
        let row = self.cursor().0;
        if row + 1 >= self.lines().len() {
            self.move_end();
        } else {
            self.editor.move_cursor(CursorMove::Down);
            self.snap_caret_back();
        }
    }

    /// Pull the caret back onto the nearest legal position at or before where
    /// it sits. Vertical movement clamps a *scalar* column onto the shorter
    /// line, which can land inside a cluster; this is where that is undone.
    fn snap_caret_back(&mut self) {
        let (row, col) = self.cursor();
        let snapped = text_cursor::snap_back(&self.lines()[row], col);
        if snapped != col {
            self.move_cursor_to(row, snapped);
        }
    }

    /// The forward-travelling counterpart of [`Self::snap_caret_back`], for
    /// primitives that scan rightward in scalars.
    fn snap_caret_forward(&mut self) {
        let (row, col) = self.cursor();
        let snapped = text_cursor::snap_forward(&self.lines()[row], col);
        if snapped != col {
            self.move_cursor_to(row, snapped);
        }
    }

    /// Move to the start of the current line.
    pub fn move_home(&mut self) {
        self.editor.move_cursor(CursorMove::Head);
    }

    /// Move to the end of the current line.
    pub fn move_end(&mut self) {
        self.editor.move_cursor(CursorMove::End);
    }

    /// Move left to the previous word boundary. `ratatui-textarea` finds the
    /// boundary by scanning scalars and its character classes do not know
    /// about combining marks, so the result is normalized back onto a legal
    /// caret position.
    pub fn move_word_left(&mut self) {
        self.editor.move_cursor(CursorMove::WordBack);
        self.snap_caret_back();
    }

    /// Move right to the next word boundary, normalized the same way but in
    /// the direction of travel.
    pub fn move_word_right(&mut self) {
        self.editor.move_cursor(CursorMove::WordForward);
        self.snap_caret_forward();
    }

    /// Undo the last text edit remembered by `ratatui-textarea`.
    pub fn undo(&mut self) {
        let _ = self.editor.undo();
    }

    /// Redo the last undone text edit remembered by `ratatui-textarea`.
    pub fn redo(&mut self) {
        let _ = self.editor.redo();
    }
}
