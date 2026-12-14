//! The binding table: defaults plus user overrides loaded from
//! `~/.burin/keybindings.json`.
//!
//! The JSON schema is a top-level array of `{ "key": string, "command": string,
//! "when"?: string }`. A leading `-` on `command` removes a binding; a command
//! naming an unknown ID is dropped. `when` is parsed and ignored for now.

use std::path::{Path, PathBuf};

use serde::Deserialize;

use crate::defaults::{is_command_id, DEFAULT_BINDINGS};
use crate::parse::{parse_sequence, KeyChord};

/// A resolved binding: the key chord sequence that fires `command`.
///
/// A single-key binding has a one-element `sequence`; a chord like
/// `"escape escape"` has multiple elements that must be pressed in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Binding {
    pub sequence: Vec<KeyChord>,
    pub command: String,
}

/// One raw entry from `keybindings.json`. Matches VS Code's schema so a user's
/// existing file parses unchanged.
#[derive(Clone, Debug, Deserialize)]
pub struct KeybindingEntry {
    pub key: String,
    pub command: String,
    #[serde(default)]
    pub when: Option<String>,
}

/// The effective binding table: defaults overlaid with user overrides.
#[derive(Clone, Debug, Default)]
pub struct KeyMap {
    bindings: Vec<Binding>,
}

impl KeyMap {
    /// The built-in defaults with no user overrides.
    pub fn defaults() -> Self {
        let bindings = DEFAULT_BINDINGS
            .iter()
            .filter_map(|(key, command)| {
                parse_sequence(key).map(|sequence| Binding {
                    sequence,
                    command: (*command).to_string(),
                })
            })
            .collect();
        Self { bindings }
    }

    /// Defaults overlaid with the given user entries.
    ///
    /// Mirrors `mergeKeybindings` in `merge.ts`: removals (`-command`) are
    /// applied first, then additions. A removal with a key strips only the
    /// matching `(key, command)`; a bare `-command` strips every binding for
    /// that command. Additions whose key is already bound to a *different*
    /// command replace that binding (last-writer-wins), and entries naming an
    /// unknown command or carrying an unparseable key are dropped.
    pub fn with_user_entries(entries: &[KeybindingEntry]) -> Self {
        let mut working = Self::defaults().bindings;

        // Removals first.
        for entry in entries {
            let Some(target) = removal_target(&entry.command) else {
                continue;
            };
            if !is_command_id(target) {
                continue;
            }
            match parse_sequence(&entry.key) {
                Some(sequence) => {
                    working.retain(|b| !(b.command == target && b.sequence == sequence));
                }
                None => {
                    // Bare `-command` (no/empty key) removes all bindings for
                    // the command; a malformed-but-nonempty key removes none.
                    if entry.key.trim().is_empty() {
                        working.retain(|b| b.command != target);
                    }
                }
            }
        }

        // Additions second.
        for entry in entries {
            if removal_target(&entry.command).is_some() {
                continue;
            }
            if !is_command_id(&entry.command) {
                continue;
            }
            let Some(sequence) = parse_sequence(&entry.key) else {
                continue;
            };
            // Replace any existing binding on the same key sequence, so two
            // commands never share one key.
            working.retain(|b| b.sequence != sequence);
            working.push(Binding {
                sequence,
                command: entry.command.clone(),
            });
        }

        Self { bindings: working }
    }

    /// Load defaults plus user overrides from `path`. Missing, empty, or
    /// malformed files fall back to defaults without panicking.
    /// Individual malformed entries are skipped while valid ones still apply.
    pub fn load(path: impl AsRef<Path>) -> Self {
        let entries = match std::fs::read_to_string(path.as_ref()) {
            Ok(raw) => parse_entries(&raw),
            Err(_) => Vec::new(),
        };
        Self::with_user_entries(&entries)
    }

    /// Load from the default `~/.burin/keybindings.json` path, falling back to
    /// the bundled defaults when the file is absent or unreadable.
    pub fn load_default() -> Self {
        match default_config_path() {
            Some(path) => Self::load(path),
            None => Self::defaults(),
        }
    }

    /// All effective bindings, in load order.
    pub fn bindings(&self) -> &[Binding] {
        &self.bindings
    }

    /// The command bound to a single-key press, if any. When multiple bindings
    /// match (the flat default table has a few cross-context overlaps such as
    /// `o` and `escape`), the last-loaded one wins, matching how overlays
    /// stack.
    pub fn command_for_key(&self, chord: &KeyChord) -> Option<&str> {
        self.bindings
            .iter()
            .rev()
            .find(|b| b.sequence.as_slice() == [*chord])
            .map(|b| b.command.as_str())
    }
}

/// If `command` is a removal (`-`-prefixed), return the target command name.
fn removal_target(command: &str) -> Option<&str> {
    command.strip_prefix('-')
}

/// Parse the JSON document into entries, mirroring `loadUserEntries`: a
/// non-array document yields no entries, and within the array each item must
/// be an object with string `key` and `command` (others skipped).
fn parse_entries(raw: &str) -> Vec<KeybindingEntry> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let value: serde_json::Value = match serde_json::from_str(trimmed) {
        Ok(value) => value,
        Err(_) => return Vec::new(),
    };
    let Some(items) = value.as_array() else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| serde_json::from_value::<KeybindingEntry>(item.clone()).ok())
        .collect()
}

/// `~/.burin/keybindings.json`.
fn default_config_path() -> Option<PathBuf> {
    burin_tui_util::paths::burin_home().map(|home| home.join("keybindings.json"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::crossterm::event::{KeyCode, KeyModifiers};

    #[test]
    fn defaults_load() {
        let map = KeyMap::defaults();
        assert_eq!(map.bindings().len(), DEFAULT_BINDINGS.len());
    }

    #[test]
    fn default_single_key_lookup() {
        let map = KeyMap::defaults();
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('c'),
                KeyModifiers::CONTROL
            )),
            Some("tui.exit")
        );
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(KeyCode::Tab, KeyModifiers::SHIFT)),
            Some("tui.prompt.cycleMode")
        );
    }

    #[test]
    fn unbound_key_returns_none() {
        let map = KeyMap::defaults();
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('x'),
                KeyModifiers::CONTROL
            )),
            None
        );
    }

    #[test]
    fn user_entry_overrides_default() {
        let entries = vec![KeybindingEntry {
            key: "ctrl+x".to_string(),
            command: "tui.exit".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('x'),
                KeyModifiers::CONTROL
            )),
            Some("tui.exit")
        );
    }

    #[test]
    fn user_addition_displaces_other_command_on_same_key() {
        // Rebind ctrl+c (default tui.exit) to tui.cancel; ctrl+c now fires
        // cancel and exit no longer maps to ctrl+c.
        let entries = vec![KeybindingEntry {
            key: "ctrl+c".to_string(),
            command: "tui.cancel".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('c'),
                KeyModifiers::CONTROL
            )),
            Some("tui.cancel")
        );
        assert!(!map.bindings().iter().any(|b| b.command == "tui.exit"
            && b.sequence
                == vec![KeyChord::with_mods(
                    KeyCode::Char('c'),
                    KeyModifiers::CONTROL
                )]));
    }

    #[test]
    fn keyed_removal_strips_one_binding() {
        let entries = vec![KeybindingEntry {
            key: "ctrl+c".to_string(),
            command: "-tui.exit".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('c'),
                KeyModifiers::CONTROL
            )),
            None
        );
    }

    #[test]
    fn bare_removal_strips_all_bindings_for_command() {
        let entries = vec![KeybindingEntry {
            key: String::new(),
            command: "-tui.cancel".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        assert!(!map.bindings().iter().any(|b| b.command == "tui.cancel"));
    }

    #[test]
    fn unknown_command_dropped() {
        let entries = vec![KeybindingEntry {
            key: "ctrl+j".to_string(),
            command: "tui.notARealCommand".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        assert_eq!(map.bindings().len(), KeyMap::defaults().bindings().len());
    }

    #[test]
    fn malformed_key_in_addition_dropped() {
        let entries = vec![KeybindingEntry {
            key: "notamod+x".to_string(),
            command: "tui.exit".to_string(),
            when: None,
        }];
        let map = KeyMap::with_user_entries(&entries);
        // Default ctrl+c→exit survives; no garbage binding added.
        assert_eq!(map.bindings().len(), KeyMap::defaults().bindings().len());
    }

    #[test]
    fn load_missing_file_falls_back_to_defaults() {
        let map = KeyMap::load("/definitely/not/a/real/path/keybindings.json");
        assert_eq!(map.bindings().len(), KeyMap::defaults().bindings().len());
    }

    #[test]
    fn load_malformed_json_falls_back_to_defaults() {
        let dir = std::env::temp_dir().join(format!("burin-input-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("malformed.json");
        std::fs::write(&path, "{ not valid json").unwrap();
        let map = KeyMap::load(&path);
        assert_eq!(map.bindings().len(), KeyMap::defaults().bindings().len());
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn load_non_array_json_falls_back_to_defaults() {
        let dir = std::env::temp_dir().join(format!("burin-input-test-na-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("object.json");
        std::fs::write(&path, r#"{"key":"ctrl+x","command":"tui.exit"}"#).unwrap();
        let map = KeyMap::load(&path);
        assert_eq!(map.bindings().len(), KeyMap::defaults().bindings().len());
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn load_valid_user_file_applies_override() {
        let dir = std::env::temp_dir().join(format!("burin-input-test-ok-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("keybindings.json");
        std::fs::write(
            &path,
            r#"[
                {"key":"ctrl+x","command":"tui.exit"},
                {"key":"bogus","command":"tui.exit"},
                {"key":"ctrl+j","command":"tui.notReal"}
            ]"#,
        )
        .unwrap();
        let map = KeyMap::load(&path);
        // The valid override applied.
        assert_eq!(
            map.command_for_key(&KeyChord::with_mods(
                KeyCode::Char('x'),
                KeyModifiers::CONTROL
            )),
            Some("tui.exit")
        );
        // The malformed key and unknown command were skipped (no extra
        // bindings beyond the one valid override added on top of defaults).
        assert_eq!(
            map.bindings().len(),
            KeyMap::defaults().bindings().len() + 1
        );
        let _ = std::fs::remove_file(&path);
    }
}
