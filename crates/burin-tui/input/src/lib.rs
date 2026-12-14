//! Keybindings parser + keymap for the Rust/ratatui TUI.
//!
//! Pure logic only: no terminal I/O, no global state, no clock. The event-loop
//! wiring translates real `crossterm` key events into [`KeyChord`]s and
//! dispatches backed Rust command IDs. Modal-specific keys are handled directly
//! by the app instead of being kept as dead command IDs.
//!
//! ```
//! use burin_tui_input::{ChordResolver, KeyChord, KeyMap, Resolved};
//! use ratatui::crossterm::event::{KeyCode, KeyModifiers};
//!
//! let map = KeyMap::defaults();
//! let mut resolver = ChordResolver::new(&map);
//! let ctrl_c = KeyChord::with_mods(KeyCode::Char('c'), KeyModifiers::CONTROL);
//! assert_eq!(resolver.resolve(ctrl_c), Resolved::Command("tui.exit".into()));
//! ```

mod defaults;
pub mod escape_sequence;
mod keymap;
mod parse;
mod resolve;

pub use defaults::{is_command_id, ALL_COMMAND_IDS, DEFAULT_BINDINGS};
pub use escape_sequence::EscapeSequenceReader;
pub use keymap::{Binding, KeyMap, KeybindingEntry};
pub use parse::{parse_key, parse_sequence, KeyChord};
pub use resolve::{ChordResolver, Resolved, CHORD_TIMEOUT};
