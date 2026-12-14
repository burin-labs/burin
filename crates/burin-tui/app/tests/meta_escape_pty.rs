//! End-to-end terminal-encoding regressions for the composer (`#5722`, `#5351`).
//!
//! These drive real bytes, not synthesized [`KeyEvent`]s. A pseudo-terminal is
//! opened, made this process's stdin, and put in raw mode; the byte sequences a
//! terminal emits for option+arrow are written into it; crossterm reads and
//! decodes them exactly as it does in the product; and the decoded events go
//! through [`TerminalInput`] — the same mapper the input thread uses — into
//! [`resolve_key`] and [`apply_action`] against a real [`App`].
//!
//! That whole chain matters here, because the defect being pinned is not in any
//! one link. `ESC ESC [ D` decodes into three unrelated events, each of which is
//! individually handled correctly: `Esc` cancels, `[` types, `D` types. Only the
//! composition destroys the user's draft. A unit test on a decoder cannot see
//! that, and a screenshot proves only what was painted.
//!
//! All of it runs in one `#[test]`: the process's stdin and crossterm's reader
//! are global, so a second test running concurrently would read the first one's
//! bytes.
//!
//! Unix only: putting real bytes in front of crossterm's parser needs a POSIX
//! pseudo-terminal. The behavior under test is not platform-specific, but the
//! way to observe it is.
#![cfg(unix)]

use std::os::fd::RawFd;
use std::time::Duration;

use burin_tui_app::core::{
    apply_action, resolve_key, run_core, Action, App, EditOp, TerminalInput,
};
use burin_tui_engine::{ChannelTransport, LocalHostResponder};
use burin_tui_input::escape_sequence::csi_key;
use burin_tui_input::{ChordResolver, KeyMap};
use ratatui::crossterm::event::{self, Event, KeyCode, KeyEvent, KeyModifiers};
use ratatui::crossterm::terminal::enable_raw_mode;

/// A pseudo-terminal, opened with plain POSIX calls so no `libutil` link is
/// needed on any of the platforms CI runs.
struct Pty {
    master: RawFd,
}

impl Pty {
    fn open() -> Self {
        unsafe {
            let master = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
            assert!(master >= 0, "posix_openpt failed");
            assert_eq!(libc::grantpt(master), 0, "grantpt failed");
            assert_eq!(libc::unlockpt(master), 0, "unlockpt failed");
            let name = libc::ptsname(master);
            assert!(!name.is_null(), "ptsname failed");
            let slave = libc::open(name, libc::O_RDWR | libc::O_NOCTTY);
            assert!(slave >= 0, "opening the pty slave failed");
            // Make the slave this process's stdin: crossterm reads terminal
            // input from stdin when stdin is a tty, so this is what puts its
            // real parser on the other end of our writes.
            assert!(libc::dup2(slave, libc::STDIN_FILENO) >= 0, "dup2 failed");
            Self { master }
        }
    }

    /// Write the bytes a terminal would emit, then read back every event
    /// crossterm produces for them, paired with whether more input was already
    /// buffered — the same pairing the input thread performs.
    fn send(&self, bytes: &[u8]) -> Vec<(Event, bool)> {
        let written = unsafe { libc::write(self.master, bytes.as_ptr().cast(), bytes.len()) };
        assert_eq!(written, bytes.len() as isize, "short write to the pty");

        let mut events = Vec::new();
        while event::poll(Duration::from_secs(2)).expect("poll the pty") {
            let event = event::read().expect("read from the pty");
            let more_buffered = event::poll(Duration::ZERO).expect("poll the pty");
            events.push((event, more_buffered));
            if !more_buffered {
                break;
            }
        }
        assert!(
            !events.is_empty(),
            "the terminal produced no events for {bytes:?}"
        );
        events
    }
}

/// A composer with a known draft and the caret at the end of it.
const DRAFT: &str = "foo bar baz";

struct Session {
    app: App,
    /// One resolver for the session's whole key stream, as `run_core` keeps —
    /// a fresh resolver per key would hide any interaction with chord state.
    resolver: ChordResolver<'static>,
    terminal_input: TerminalInput,
    transport: ChannelTransport,
}

impl Session {
    fn new() -> Self {
        let (transport, _requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.composer.insert_str(DRAFT);
        // The resolver borrows the keymap for the session's lifetime; leaking a
        // handful of default keymaps in a test is cheaper than threading a
        // lifetime through the fixture.
        let keymap: &'static KeyMap = Box::leak(Box::new(KeyMap::defaults()));
        Self {
            app,
            resolver: ChordResolver::new(keymap),
            terminal_input: TerminalInput::new(),
            transport,
        }
    }

    /// Feed the terminal's events through the product's own mapping and key
    /// resolution, exactly as the interactive loop does.
    fn apply(&mut self, events: Vec<(Event, bool)>) {
        for (event, more_buffered) in events {
            let inputs = self.terminal_input.map(event, more_buffered);
            self.dispatch(inputs);
        }
        // The terminal has gone quiet; the loop flushes anything still held.
        let held = self.terminal_input.flush();
        self.dispatch(held);
    }

    fn dispatch(&mut self, inputs: Vec<burin_tui_app::core::AppInput>) {
        for input in inputs {
            let burin_tui_app::core::AppInput::Key(key) = input else {
                continue;
            };
            let action = resolve_key(&self.app, &mut self.resolver, key);
            apply_action(&mut self.app, &self.transport, action).expect("apply action");
        }
    }

    fn text(&self) -> String {
        self.app.composer.text()
    }

    fn column(&self) -> usize {
        self.app.composer.cursor().1
    }
}

/// One terminal encoding of a caret-movement key: the bytes it puts on the
/// wire, who emits them, and where the caret must end up in [`DRAFT`] when the
/// caret starts at the end of the draft.
struct Encoding {
    bytes: &'static [u8],
    source: &'static str,
    expected_column: usize,
}

#[test]
fn terminal_encodings_move_the_caret_without_destroying_the_draft() {
    let pty = Pty::open();
    enable_raw_mode().expect("raw mode on the pty");

    queued_text_burst_reaches_composer_before_repaint(&pty);

    // --- The defect: a meta-prefixed sequence must not read as "cancel". ---
    //
    // crossterm decodes `ESC ESC [ D` into three events. Before the fix the
    // leading `Esc` reached `tui.cancel`, which clears a non-empty composer,
    // and the remaining `[` and `D` were typed into the emptied buffer — so the
    // draft became "[D". Both halves are asserted: the text is intact, and the
    // caret moved.
    let mut session = Session::new();
    session.apply(pty.send(b"\x1b\x1b[D"));
    assert_eq!(
        session.text(),
        DRAFT,
        "option+left on a meta-prefixed terminal destroyed the draft"
    );
    assert_eq!(
        session.column(),
        8,
        "option+left must move the caret to the start of the last word"
    );

    // --- Every encoding that names word movement lands in the same place. ---
    let word_left = [
        Encoding {
            bytes: b"\x1b\x1b[D",
            source: "meta-prefixed option+left (Terminal.app 'Option as Meta')",
            expected_column: 8,
        },
        Encoding {
            bytes: b"\x1b[1;3D",
            source: "kitty/iTerm2/Ghostty/WezTerm, xterm modifyOtherKeys",
            expected_column: 8,
        },
        Encoding {
            bytes: b"\x1bb",
            source: "readline meta-b; iTerm2 'Natural Text Editing'",
            expected_column: 8,
        },
        Encoding {
            bytes: b"\x1b[1;5D",
            source: "ctrl+left, widely emitted",
            expected_column: 8,
        },
        Encoding {
            bytes: b"\x1b\x1b[1;3D",
            source: "meta prefix over an already-modified sequence",
            expected_column: 8,
        },
    ];
    for encoding in word_left {
        let mut session = Session::new();
        session.apply(pty.send(encoding.bytes));
        assert_eq!(
            session.text(),
            DRAFT,
            "{}: {:?} must not edit the buffer",
            encoding.source,
            encoding.bytes
        );
        assert_eq!(
            session.column(),
            encoding.expected_column,
            "{}: {:?} must move the caret one word left",
            encoding.source,
            encoding.bytes
        );
    }

    // The mirror direction, from the start of the draft.
    for bytes in [&b"\x1b\x1b[C"[..], &b"\x1b[1;3C"[..], &b"\x1bf"[..]] {
        let mut session = Session::new();
        session.app.composer.move_home();
        session.apply(pty.send(bytes));
        assert_eq!(session.text(), DRAFT, "{bytes:?} must not edit the buffer");
        assert_eq!(
            session.column(),
            4,
            "{bytes:?} must move the caret one word right"
        );
    }

    // --- cmd+arrow is bound rather than degrading to a character move. ---
    let mut session = Session::new();
    session.apply(pty.send(b"\x1b[1;9D"));
    assert_eq!(session.text(), DRAFT);
    assert_eq!(
        session.column(),
        0,
        "cmd+left must move to the line start, not one character"
    );

    // --- The control that the fix must not slow down or swallow. ---
    //
    // A pressed Escape is the last thing in the read buffer, so it is never
    // held, and it still clears a non-empty composer on the very same event.
    let mut session = Session::new();
    let escape = pty.send(b"\x1b");
    assert_eq!(
        escape.len(),
        1,
        "a lone escape must decode as exactly one event"
    );
    assert!(
        !escape[0].1,
        "a lone escape must not report buffered input; that is what distinguishes it"
    );
    session.apply(escape);
    assert_eq!(
        session.text(),
        "",
        "Escape must still cancel: it clears a non-empty composer"
    );

    // A *single* escape before a printable key never reaches the reassembly at
    // all: crossterm folds it into ALT itself. Pinning it records why only the
    // doubled form needed fixing, and proves a fast typist's escape is not
    // being swallowed on the way through.
    let single_prefixed = pty.send(b"\x1bZ");
    assert_eq!(
        single_prefixed.len(),
        1,
        "ESC before a letter must decode as one ALT-modified key"
    );
    let mut session = Session::new();
    session.apply(single_prefixed);
    assert_eq!(
        session.text(),
        DRAFT,
        "an ALT-modified letter is not a cancel and is not typed"
    );

    // Mashing Escape must still cancel. crossterm consumes a doubled escape as
    // one Escape event, so the draft clears exactly once.
    let mut session = Session::new();
    session.apply(pty.send(b"\x1b\x1b"));
    assert_eq!(session.text(), "", "a doubled Escape must still cancel");

    // The SS3 form of the same defect, application cursor-key mode.
    let mut session = Session::new();
    session.apply(pty.send(b"\x1b\x1bOD"));
    assert_eq!(
        session.text(),
        DRAFT,
        "meta-prefixed SS3 destroyed the draft"
    );
    assert_eq!(session.column(), 8, "meta-prefixed SS3 must move one word");

    // And the readline meta form with the escape doubled.
    let mut session = Session::new();
    session.apply(pty.send(b"\x1b\x1bb"));
    assert_eq!(session.text(), DRAFT);
    assert_eq!(
        session.column(),
        8,
        "meta-prefixed meta-b must move one word"
    );

    // --- The decoder's table cannot drift from crossterm's. ---
    //
    // For every sequence, ask crossterm what the *unprefixed* bytes mean and
    // assert `csi_key` agrees. This is what keeps the reassembly from becoming
    // a second, quietly diverging escape-sequence parser.
    for body_and_final in [
        "D", "C", "A", "B", "H", "F", "3~", "2~", "5~", "6~", "1;5C", "1;2D", "1;3A",
    ] {
        let mut bytes = vec![0x1b, b'['];
        bytes.extend(body_and_final.as_bytes());
        let events = pty.send(&bytes);
        assert_eq!(
            events.len(),
            1,
            "unprefixed {body_and_final:?} must decode as one event"
        );
        let Event::Key(expected) = events[0].0 else {
            panic!("unprefixed {body_and_final:?} did not decode as a key");
        };

        let (body, final_byte) = body_and_final.split_at(body_and_final.len() - 1);
        let decoded = csi_key('[', body, final_byte.chars().next().unwrap())
            .unwrap_or_else(|| panic!("csi_key does not know {body_and_final:?}"));
        assert_eq!(
            (decoded.code, decoded.modifiers),
            (expected.code, expected.modifiers),
            "csi_key disagrees with crossterm about ESC [ {body_and_final}"
        );
    }
}

/// #11408: a single PTY read delivers the complete burst, even when a busy
/// frame loop has not serviced its channel yet. Pin the actual decoder,
/// mapper, queue, key resolver and composer together. A per-key repaint leaves
/// the tail waiting behind every expensive frame, appearing lost under load.
fn queued_text_burst_reaches_composer_before_repaint(pty: &Pty) {
    const PAYLOAD: &str = "WRAP_START alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega alpha beta gamma delta epsilon WRAP_END";
    let mut mapper = TerminalInput::new();
    let (key_tx, key_rx) = tokio::sync::mpsc::unbounded_channel();
    for (event, more) in pty.send(PAYLOAD.as_bytes()) {
        for input in mapper.map(event, more) {
            key_tx.send(input).unwrap();
        }
    }
    drop(key_tx);
    let (transport, _requests) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (_frame_tx, mut frames) = tokio::sync::mpsc::unbounded_channel();
    let mut app = App::new();
    let mut painted = Vec::new();
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frames,
            &keymap,
            &responder,
            |app| {
                painted.push(app.composer.text());
                Ok(())
            },
        ))
        .unwrap();
    assert_eq!(
        app.composer.text(),
        PAYLOAD,
        "every byte and both markers must arrive"
    );
    assert_eq!(painted[0], "", "control: initial render happened");
    assert_eq!(
        painted[1], PAYLOAD,
        "a loaded repaint must not strand the tail behind per-key frames"
    );
}

/// The keymap must actually bind every encoding the reassembly can produce —
/// a reassembled `Alt+Left` that nothing listens for would be a silent no-op.
#[test]
fn reassembled_keys_resolve_to_word_movement() {
    let app = App::new();
    let keymap = KeyMap::defaults();
    for (key, expected) in [
        (
            KeyEvent::new(KeyCode::Left, KeyModifiers::ALT),
            Action::Edit(EditOp::WordLeft),
        ),
        (
            KeyEvent::new(KeyCode::Right, KeyModifiers::ALT),
            Action::Edit(EditOp::WordRight),
        ),
        (
            KeyEvent::new(KeyCode::Left, KeyModifiers::SUPER),
            Action::Edit(EditOp::Home),
        ),
        (
            KeyEvent::new(KeyCode::Right, KeyModifiers::SUPER),
            Action::Edit(EditOp::End),
        ),
    ] {
        let mut resolver = ChordResolver::new(&keymap);
        assert_eq!(
            resolve_key(&app, &mut resolver, key),
            expected,
            "{key:?} must resolve to {expected:?}"
        );
    }
}
