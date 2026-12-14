//! Reassembly of meta-prefixed escape sequences (`#5722`).
//!
//! A terminal configured to "use Option as Meta" encodes option+left not as
//! `CSI 1;3D` but as `ESC ESC [ D` — the escape sequence for Left with a bare
//! `ESC` glued to the front. crossterm's parser reaches the two adjacent
//! escapes, decides the first one is a standalone Escape keypress, consumes
//! both, and hands the application three unrelated events: `Esc`, `[`, `D`.
//!
//! In the product that is worse than a key that does nothing. `Esc` is the
//! cancel control, so it clears the composer; then `[` and `D` are typed into
//! the now-empty buffer. Pressing option+left destroys the user's draft and
//! replaces it with `[D`.
//!
//! The information needed to tell the two cases apart is not lost, only
//! dropped: a real Escape keypress is the last thing in the terminal's read
//! buffer, whereas a meta prefix is followed — in the same read, within the
//! same handful of microseconds — by the rest of its sequence. crossterm uses
//! exactly this "is more input already available" signal internally to decide
//! whether a trailing `ESC` starts a sequence; it just cannot apply it to the
//! `ESC ESC` case. This module restores it at the one boundary that still has
//! it: the loop that reads terminal events.
//!
//! That is a structural signal, not a timing heuristic. Nothing here consults a
//! clock, and a lone `Esc` is never delayed — it is forwarded on the same call
//! that produced it, so turn cancellation stays immediate. Only an `Esc` that
//! arrived glued to more input is held, and it is held for exactly as long as
//! it takes to read the events already sitting in the buffer.
//!
//! Sequences are reassembled to bytes and decoded by [`csi_key`], whose mapping
//! is pinned against crossterm's own decoding of the identical unprefixed bytes
//! (see the app crate's `tests/meta_escape_pty.rs`), so the two cannot drift apart.

use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyEventKind, KeyModifiers};

/// Longest escape-sequence body to buffer before concluding the input was not
/// a sequence after all. Real CSI bodies are a handful of bytes; this only
/// bounds how much can be held if a terminal emits something unexpected.
const MAX_BODY_LEN: usize = 32;

/// What the reader is currently waiting for.
#[derive(Debug, Default)]
enum State {
    /// Nothing held; events pass straight through.
    #[default]
    Idle,
    /// An `Esc` arrived with more input already buffered. It is either a meta
    /// prefix or a real Escape followed by unrelated input, and the next event
    /// decides which.
    HeldEscape,
    /// A `CSI`/`SS3` introducer followed the held `Esc`. Collecting the body up
    /// to its final byte.
    Collecting {
        /// `[` for CSI, `O` for SS3.
        introducer: char,
        /// Body characters seen so far, final byte excluded.
        body: String,
    },
}

/// Reassembles the escape sequences crossterm splits apart, and passes
/// everything else through untouched.
///
/// Feed it every key event the terminal produces, in order, along with whether
/// the terminal had more input already buffered at the moment that event was
/// read. It returns the key events the application should act on.
#[derive(Debug, Default)]
pub struct EscapeSequenceReader {
    state: State,
}

impl EscapeSequenceReader {
    /// A reader holding nothing.
    pub fn new() -> Self {
        Self::default()
    }

    /// Feed one key event. `more_buffered` is whether the terminal had another
    /// event already waiting when this one was read.
    ///
    /// Returns the events to act on: normally just the one fed in, empty while
    /// a sequence is being collected, and the reassembled key when one
    /// completes. When a held prefix turns out not to have started a sequence,
    /// the held events come back out in the order they arrived, so nothing the
    /// user typed is lost.
    pub fn feed(&mut self, key: KeyEvent, more_buffered: bool) -> Vec<KeyEvent> {
        // Releases and repeats never participate in a sequence.
        if key.kind == KeyEventKind::Release {
            return vec![key];
        }

        match std::mem::take(&mut self.state) {
            State::Idle => self.begin(key, more_buffered),
            State::HeldEscape => self.after_escape(key),
            State::Collecting { introducer, body } => self.collect(introducer, body, key),
        }
    }

    /// Release anything held without waiting for more key events. The caller
    /// uses this when the next terminal event is not a key press (a resize, a
    /// paste, a focus change) or when the terminal goes quiet, so a held `Esc`
    /// can never be stranded.
    pub fn flush(&mut self) -> Vec<KeyEvent> {
        match std::mem::take(&mut self.state) {
            State::Idle => Vec::new(),
            State::HeldEscape => vec![escape()],
            State::Collecting { introducer, body } => literal(introducer, &body),
        }
    }

    /// True while events are being held. Exposed so a caller can tell whether
    /// [`Self::flush`] has anything to release.
    pub fn is_holding(&self) -> bool {
        !matches!(self.state, State::Idle)
    }

    fn begin(&mut self, key: KeyEvent, more_buffered: bool) -> Vec<KeyEvent> {
        // A bare Esc glued to more input is a prefix, not a keypress. Anything
        // else — including a lone Esc, which is the cancel control — passes
        // through immediately.
        if key.code == KeyCode::Esc && key.modifiers.is_empty() && more_buffered {
            self.state = State::HeldEscape;
            return Vec::new();
        }
        vec![key]
    }

    fn after_escape(&mut self, key: KeyEvent) -> Vec<KeyEvent> {
        match key.code {
            // `ESC [` (CSI) and `ESC O` (SS3) are the two sequence introducers.
            // `O` is an uppercase letter, so crossterm reports it with SHIFT;
            // that is the character's own casing, not a chord the user pressed.
            KeyCode::Char(introducer @ ('[' | 'O'))
                if key.modifiers.difference(KeyModifiers::SHIFT).is_empty() =>
            {
                self.state = State::Collecting {
                    introducer,
                    body: String::new(),
                };
                Vec::new()
            }
            // `ESC` immediately followed by a printable key is the other meta
            // encoding (readline's `ESC b`), which crossterm already reports as
            // ALT when it sees a single escape. Here the escape was doubled, so
            // apply the modifier ourselves rather than typing the character.
            KeyCode::Char(_) => vec![with_alt(key)],
            // The held Esc was a real Escape after all, and this key is
            // unrelated. Emit both, in order.
            _ => vec![escape(), key],
        }
    }

    fn collect(&mut self, introducer: char, mut body: String, key: KeyEvent) -> Vec<KeyEvent> {
        let KeyCode::Char(ch) = key.code else {
            // A non-character interrupted the sequence: it was never one.
            let mut events = literal(introducer, &body);
            events.push(key);
            return events;
        };

        if is_final_byte(ch) {
            // The sequence is complete. A body we understand becomes the key it
            // names, with the meta prefix folded in as ALT. One we do not
            // understand is dropped: swallowing an unrecognized control
            // sequence is silent, but typing its bytes into the composer is
            // the data-loss this module exists to prevent.
            return match csi_key(introducer, &body, ch) {
                Some(decoded) => vec![with_alt(decoded)],
                None => Vec::new(),
            };
        }

        if !is_body_byte(ch) || body.len() >= MAX_BODY_LEN {
            // Not a well-formed sequence. Give back everything held.
            let mut events = literal(introducer, &body);
            events.push(key);
            return events;
        }

        body.push(ch);
        self.state = State::Collecting { introducer, body };
        Vec::new()
    }
}

/// A plain Escape keypress.
fn escape() -> KeyEvent {
    KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)
}

/// The held events as the literal characters they were, for when the input
/// turned out not to be an escape sequence.
fn literal(introducer: char, body: &str) -> Vec<KeyEvent> {
    let mut events = vec![
        escape(),
        KeyEvent::new(KeyCode::Char(introducer), KeyModifiers::NONE),
    ];
    events.extend(
        body.chars()
            .map(|ch| KeyEvent::new(KeyCode::Char(ch), KeyModifiers::NONE)),
    );
    events
}

/// The same key with ALT added — the meaning of the meta prefix.
fn with_alt(key: KeyEvent) -> KeyEvent {
    KeyEvent::new(key.code, key.modifiers | KeyModifiers::ALT)
}

/// ECMA-48 final byte: `@` through `~`, the byte that ends a control sequence.
fn is_final_byte(ch: char) -> bool {
    ('\u{40}'..='\u{7E}').contains(&ch)
}

/// ECMA-48 parameter (`0`–`?`) or intermediate (space–`/`) byte: what may
/// appear between the introducer and the final byte.
fn is_body_byte(ch: char) -> bool {
    ('\u{30}'..='\u{3F}').contains(&ch) || ('\u{20}'..='\u{2F}').contains(&ch)
}

/// The key a control sequence names, given its introducer, parameter body and
/// final byte — the xterm/DEC encoding every mainstream terminal emits.
///
/// Returns `None` for sequences that name no key (device reports, mode
/// settings, function keys this product does not bind), which the caller drops.
///
/// This is not a second parser competing with crossterm's: the app crate's
/// `tests/meta_escape_pty.rs` feeds each unprefixed sequence through crossterm
/// itself and asserts the two agree, so the table cannot drift from the source
/// of truth it mirrors.
pub fn csi_key(introducer: char, body: &str, final_byte: char) -> Option<KeyEvent> {
    let mut params = body.split(';');
    let first = params.next().unwrap_or("");
    let modifiers = params
        .next()
        .and_then(|raw| raw.parse::<u8>().ok())
        .map(modifiers_from_param)
        .unwrap_or(KeyModifiers::NONE);

    // SS3 (`ESC O`) carries the cursor keys in application mode with the same
    // final bytes as CSI.
    let code = match final_byte {
        'A' => KeyCode::Up,
        'B' => KeyCode::Down,
        'C' => KeyCode::Right,
        'D' => KeyCode::Left,
        'H' => KeyCode::Home,
        'F' => KeyCode::End,
        // `CSI <n> ~` is the numbered-key form. The numbers are the VT220
        // assignments xterm kept.
        '~' if introducer == '[' => match first.parse::<u8>().ok()? {
            1 | 7 => KeyCode::Home,
            2 => KeyCode::Insert,
            3 => KeyCode::Delete,
            4 | 8 => KeyCode::End,
            5 => KeyCode::PageUp,
            6 => KeyCode::PageDown,
            _ => return None,
        },
        _ => return None,
    };
    Some(KeyEvent::new(code, modifiers))
}

/// xterm's modifier parameter: one more than a bitmask of shift/alt/ctrl/super.
fn modifiers_from_param(param: u8) -> KeyModifiers {
    let bits = param.saturating_sub(1);
    let mut modifiers = KeyModifiers::NONE;
    if bits & 0b0001 != 0 {
        modifiers |= KeyModifiers::SHIFT;
    }
    if bits & 0b0010 != 0 {
        modifiers |= KeyModifiers::ALT;
    }
    if bits & 0b0100 != 0 {
        modifiers |= KeyModifiers::CONTROL;
    }
    if bits & 0b1000 != 0 {
        modifiers |= KeyModifiers::SUPER;
    }
    modifiers
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ch(c: char) -> KeyEvent {
        KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    /// The whole point: a lone Escape is never held, so cancelling a turn stays
    /// immediate. `more_buffered` is false because a real keypress is the last
    /// thing in the read buffer.
    #[test]
    fn lone_escape_passes_through_immediately() {
        let mut reader = EscapeSequenceReader::new();
        assert_eq!(reader.feed(escape(), false), vec![escape()]);
        assert!(!reader.is_holding());
    }

    /// `ESC ESC [ D` — the sequence that used to clear the composer and type
    /// `[D` into it — becomes the one key it means.
    #[test]
    fn meta_prefixed_left_becomes_alt_left() {
        let mut reader = EscapeSequenceReader::new();
        assert_eq!(reader.feed(escape(), true), vec![]);
        assert_eq!(reader.feed(ch('['), true), vec![]);
        assert_eq!(
            reader.feed(
                KeyEvent::new(KeyCode::Char('D'), KeyModifiers::SHIFT),
                false
            ),
            vec![KeyEvent::new(KeyCode::Left, KeyModifiers::ALT)]
        );
        assert!(!reader.is_holding());
    }

    /// The SS3 form (`ESC ESC O D`, cursor keys in application mode) works the
    /// same way. Its introducer is an uppercase letter, so crossterm reports it
    /// carrying SHIFT — that must not stop it being recognized.
    #[test]
    fn meta_prefixed_ss3_arrow_becomes_alt_arrow() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        assert_eq!(
            reader.feed(KeyEvent::new(KeyCode::Char('O'), KeyModifiers::SHIFT), true),
            vec![]
        );
        assert_eq!(
            reader.feed(
                KeyEvent::new(KeyCode::Char('D'), KeyModifiers::SHIFT),
                false
            ),
            vec![KeyEvent::new(KeyCode::Left, KeyModifiers::ALT)]
        );
    }

    /// The modifier parameters of the inner sequence survive, with the meta
    /// prefix folded in on top.
    #[test]
    fn meta_prefixed_modified_sequence_keeps_both_modifiers() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        reader.feed(ch('['), true);
        reader.feed(ch('1'), true);
        reader.feed(ch(';'), true);
        reader.feed(ch('5'), true);
        assert_eq!(
            reader.feed(
                KeyEvent::new(KeyCode::Char('C'), KeyModifiers::SHIFT),
                false
            ),
            vec![KeyEvent::new(
                KeyCode::Right,
                KeyModifiers::CONTROL | KeyModifiers::ALT
            )]
        );
    }

    /// An Escape that was glued to unrelated input is still an Escape: both
    /// events come back out, in order, so neither the cancel nor the keystroke
    /// is swallowed.
    #[test]
    fn escape_followed_by_unrelated_key_releases_both() {
        let mut reader = EscapeSequenceReader::new();
        assert_eq!(reader.feed(escape(), true), vec![]);
        assert_eq!(
            reader.feed(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE), false),
            vec![escape(), KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)]
        );
    }

    /// A doubled escape before a printable key is the readline meta form, and
    /// must not type the character.
    #[test]
    fn meta_prefixed_letter_becomes_alt_letter() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        assert_eq!(
            reader.feed(ch('b'), false),
            vec![KeyEvent::new(KeyCode::Char('b'), KeyModifiers::ALT)]
        );
    }

    /// A malformed body gives everything back rather than eating keystrokes.
    #[test]
    fn malformed_sequence_releases_what_it_held() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        reader.feed(ch('['), true);
        reader.feed(ch('1'), true);
        assert_eq!(
            reader.feed(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE), false),
            vec![
                escape(),
                ch('['),
                ch('1'),
                KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)
            ]
        );
    }

    /// A held prefix is never stranded: if the next terminal event is not a key
    /// press, the caller flushes and the Escape takes effect.
    #[test]
    fn flush_releases_a_held_escape() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        assert!(reader.is_holding());
        assert_eq!(reader.flush(), vec![escape()]);
        assert!(!reader.is_holding());
        assert_eq!(reader.flush(), vec![]);
    }

    /// Ordinary typing is untouched, whatever the buffering looks like — a fast
    /// typist filling the read buffer must not change what their keys mean.
    #[test]
    fn ordinary_keys_pass_through_regardless_of_buffering() {
        let mut reader = EscapeSequenceReader::new();
        for more in [true, false] {
            assert_eq!(reader.feed(ch('x'), more), vec![ch('x')]);
            assert_eq!(
                reader.feed(KeyEvent::new(KeyCode::Left, KeyModifiers::ALT), more),
                vec![KeyEvent::new(KeyCode::Left, KeyModifiers::ALT)]
            );
            assert!(!reader.is_holding());
        }
    }

    /// An unbounded body cannot be held forever.
    #[test]
    fn overlong_body_gives_up_and_releases() {
        let mut reader = EscapeSequenceReader::new();
        reader.feed(escape(), true);
        reader.feed(ch('['), true);
        for _ in 0..MAX_BODY_LEN {
            assert!(reader.feed(ch('1'), true).is_empty());
        }
        let released = reader.feed(ch('2'), false);
        assert_eq!(released.len(), MAX_BODY_LEN + 3);
        assert_eq!(released[0], escape());
        assert!(!reader.is_holding());
    }
}
