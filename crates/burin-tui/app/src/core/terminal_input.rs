//! Terminal event -> [`AppInput`] mapping (`#5722`).
//!
//! One owner for "what did the terminal just tell us". The input thread does
//! the blocking read; everything that decides what a read *means* lives here,
//! so it can be driven from a test with real bytes instead of only from a
//! running product.
//!
//! The interesting part is escape-sequence reassembly. Terminals configured to
//! send Option as Meta encode option+arrow as a doubled escape, which crossterm
//! splits into a bare `Esc` plus the loose characters of the sequence — turning
//! a cursor move into "cancel, then type `[D`". [`EscapeSequenceReader`] puts
//! those back together; see its module docs for why the signal it uses is
//! structural rather than a timing guess.

use ratatui::crossterm::event::{Event, MouseEventKind};

use burin_tui_input::EscapeSequenceReader;

use super::runtime::AppInput;

/// Transcript lines moved per mouse-wheel notch (the common terminal default).
const MOUSE_WHEEL_SCROLL_LINES: i32 = 3;

/// Maps the terminal's event stream onto the app's input stream, carrying the
/// escape-sequence state that spans more than one event.
#[derive(Debug, Default)]
pub struct TerminalInput {
    escapes: EscapeSequenceReader,
}

impl TerminalInput {
    /// A mapper holding nothing.
    pub fn new() -> Self {
        Self::default()
    }

    /// Map one terminal event onto the app inputs it produces.
    ///
    /// `more_buffered` is whether the terminal had another event already
    /// waiting when this one was read — the signal that separates a real
    /// Escape keypress from the escape that prefixes a control sequence.
    ///
    /// Returns zero inputs while a sequence is mid-reassembly, and more than
    /// one when a held prefix turns out not to have started a sequence.
    pub fn map(&mut self, event: Event, more_buffered: bool) -> Vec<AppInput> {
        // Only key events participate in a sequence. Anything else means the
        // sequence ended, so release whatever is held before handling it —
        // a held Escape must never wait on a keystroke that may not come.
        if let Event::Key(key) = event {
            return self
                .escapes
                .feed(key, more_buffered)
                .into_iter()
                .map(AppInput::Key)
                .collect();
        }

        let mut inputs: Vec<AppInput> = self
            .escapes
            .flush()
            .into_iter()
            .map(AppInput::Key)
            .collect();
        match event {
            Event::Paste(text) => inputs.push(AppInput::Paste(text)),
            Event::FocusGained => inputs.push(AppInput::Focus(true)),
            Event::FocusLost => inputs.push(AppInput::Focus(false)),
            Event::Resize(_, _) => inputs.push(AppInput::Resize),
            // Mouse events only arrive while capture is enabled
            // (`should_enable_mouse`, default off). Wheel scrolls the
            // transcript with the pageOlder/pageNewer sign convention
            // (up = older = negative); other mouse events are ignored.
            Event::Mouse(mouse) => match mouse.kind {
                MouseEventKind::ScrollUp => {
                    inputs.push(AppInput::Scroll(-MOUSE_WHEEL_SCROLL_LINES))
                }
                MouseEventKind::ScrollDown => {
                    inputs.push(AppInput::Scroll(MOUSE_WHEEL_SCROLL_LINES))
                }
                _ => {}
            },
            Event::Key(_) => unreachable!("handled above"),
        }
        inputs
    }

    /// Release anything held because the terminal went quiet. The input thread
    /// calls this when a poll times out, so a held Escape is bounded by the
    /// poll interval rather than by the user's next keystroke.
    pub fn flush(&mut self) -> Vec<AppInput> {
        self.escapes
            .flush()
            .into_iter()
            .map(AppInput::Key)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

    fn key(code: KeyCode, modifiers: KeyModifiers) -> Event {
        Event::Key(KeyEvent::new(code, modifiers))
    }

    /// The destructive case, at the mapping layer: the three events crossterm
    /// produces for `ESC ESC [ D` become one word-movement key, and in
    /// particular no `Esc` reaches the app to cancel anything.
    #[test]
    fn meta_prefixed_arrow_maps_to_a_single_alt_arrow() {
        let mut input = TerminalInput::new();
        assert!(input
            .map(key(KeyCode::Esc, KeyModifiers::NONE), true)
            .is_empty());
        assert!(input
            .map(key(KeyCode::Char('['), KeyModifiers::NONE), true)
            .is_empty());
        let mapped = input.map(key(KeyCode::Char('D'), KeyModifiers::SHIFT), false);
        assert_eq!(
            mapped,
            vec![AppInput::Key(KeyEvent::new(
                KeyCode::Left,
                KeyModifiers::ALT
            ))]
        );
    }

    /// A real Escape still arrives as one input on the same call.
    #[test]
    fn lone_escape_maps_straight_through() {
        let mut input = TerminalInput::new();
        assert_eq!(
            input.map(key(KeyCode::Esc, KeyModifiers::NONE), false),
            vec![AppInput::Key(KeyEvent::new(
                KeyCode::Esc,
                KeyModifiers::NONE
            ))]
        );
    }

    /// A held Escape is released ahead of a non-key event rather than being
    /// stranded behind it.
    #[test]
    fn non_key_event_releases_a_held_escape_first() {
        let mut input = TerminalInput::new();
        assert!(input
            .map(key(KeyCode::Esc, KeyModifiers::NONE), true)
            .is_empty());
        assert_eq!(
            input.map(Event::Resize(80, 24), false),
            vec![
                AppInput::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)),
                AppInput::Resize
            ]
        );
    }

    /// And released when the terminal simply goes quiet.
    #[test]
    fn quiet_terminal_releases_a_held_escape() {
        let mut input = TerminalInput::new();
        input.map(key(KeyCode::Esc, KeyModifiers::NONE), true);
        assert_eq!(
            input.flush(),
            vec![AppInput::Key(KeyEvent::new(
                KeyCode::Esc,
                KeyModifiers::NONE
            ))]
        );
        assert!(input.flush().is_empty());
    }

    #[test]
    fn wheel_scroll_keeps_the_transcript_sign_convention() {
        let mut input = TerminalInput::new();
        let up = Event::Mouse(ratatui::crossterm::event::MouseEvent {
            kind: MouseEventKind::ScrollUp,
            column: 0,
            row: 0,
            modifiers: KeyModifiers::NONE,
        });
        assert_eq!(input.map(up, false), vec![AppInput::Scroll(-3)]);
    }
}
