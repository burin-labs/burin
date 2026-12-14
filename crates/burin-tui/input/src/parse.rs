//! VS Code-style key-string parser for Rust TUI keybinding config files.
//!
//! A single key is `"ctrl+shift+f"`: `+`-split tokens, lowercased; the last
//! token is the base key and the leading tokens are modifiers. A chord is a
//! space-separated sequence of single keys, e.g. `"escape escape"` (the
//! Esc-Esc walk-back) or `"ctrl+k ctrl+s"` (leader-style). The parser accepts
//! sequences so chord bindings round-trip through the same field.

use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

/// One key press: a base [`KeyCode`] plus the set of held [`KeyModifiers`].
///
/// Equality/hash come from the derived impls on `KeyCode`/`KeyModifiers`, so
/// `KeyChord` works as a map key and compares structurally.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct KeyChord {
    pub code: KeyCode,
    pub modifiers: KeyModifiers,
}

impl KeyChord {
    /// A chord with no modifiers.
    pub fn new(code: KeyCode) -> Self {
        Self {
            code,
            modifiers: KeyModifiers::NONE,
        }
    }

    /// A chord with the given modifiers.
    pub fn with_mods(code: KeyCode, modifiers: KeyModifiers) -> Self {
        Self { code, modifiers }
    }

    /// Canonicalize a real crossterm [`KeyEvent`] into the same chord shape
    /// [`parse_key`] produces, so a declared `shift+<letter>` binding matches
    /// the event the terminal actually delivers.
    ///
    /// crossterm reports a shifted letter two different ways depending on the
    /// terminal: a legacy terminal sends the uppercase char *with* the SHIFT
    /// bit set (`Char('O') + SHIFT`), while the Kitty keyboard protocol's
    /// "report alternate keys" mode sends the shifted char with SHIFT *cleared*
    /// (`Char('O')`, no modifier). `parse_key` always lowercases the base, so a
    /// binding for `"shift+o"` is `Char('o') + SHIFT` and neither raw event
    /// matches. We normalize both to that canonical form: lowercase the char,
    /// and if it was an uppercase letter, set SHIFT. A plain lowercase letter
    /// is left untouched so plain-letter bindings keep matching.
    pub fn from_event(event: KeyEvent) -> Self {
        match event.code {
            KeyCode::Char(c) if c.is_uppercase() => {
                // Lowercase the base the same way `parse_key` lowercases its
                // token (`to_lowercase`, Unicode-aware). A single keypress maps
                // to one char; if it would expand to several, keep the original.
                let mut lowered = c.to_lowercase();
                let base = match (lowered.next(), lowered.next()) {
                    (Some(first), None) => first,
                    _ => c,
                };
                Self {
                    code: KeyCode::Char(base),
                    modifiers: event.modifiers | KeyModifiers::SHIFT,
                }
            }
            // Terminals report Shift+Tab as `BackTab` (legacy `CSI Z` and
            // CSI-u alike); `parse_key("shift+tab")` is `Tab + SHIFT`.
            KeyCode::BackTab => Self {
                code: KeyCode::Tab,
                modifiers: event.modifiers | KeyModifiers::SHIFT,
            },
            _ => Self {
                code: event.code,
                modifiers: event.modifiers,
            },
        }
    }
}

/// Parse a single key string like `"cmd+shift+f"` or `"f12"`.
///
/// Mirrors `parseKey` in `parse.ts`: returns `None` for empty or malformed
/// input (unknown modifier token, empty base key). Modifier order is
/// irrelevant; `cmd` maps to crossterm's `SUPER`, `meta`/`super`/`win` are
/// aliases for it. (Crossterm has a separate `META` flag, but the TS layer
/// treats Cmd as the single "meta" modifier, so we pin `cmd` to `SUPER` and
/// leave crossterm's `META` unused for round-trip parity.)
pub fn parse_key(raw: &str) -> Option<KeyChord> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let tokens: Vec<String> = trimmed
        .split('+')
        .map(|t| t.trim().to_lowercase())
        .filter(|t| !t.is_empty())
        .collect();
    if tokens.is_empty() {
        return None;
    }
    let (base_token, modifier_tokens) = tokens.split_last()?;

    let mut modifiers = KeyModifiers::NONE;
    for token in modifier_tokens {
        modifiers |= modifier_for(token)?;
    }
    let code = base_code_for(base_token)?;
    Some(KeyChord { code, modifiers })
}

/// Parse a (possibly multi-key) binding string into a chord sequence.
///
/// Single keys yield a one-element vector; space-separated keys yield one
/// `KeyChord` per token. Returns `None` if any element fails to parse, so a
/// malformed binding is rejected wholesale rather than half-applied.
pub fn parse_sequence(raw: &str) -> Option<Vec<KeyChord>> {
    let chords: Vec<KeyChord> = raw
        .split_whitespace()
        .map(parse_key)
        .collect::<Option<Vec<_>>>()?;
    if chords.is_empty() {
        None
    } else {
        Some(chords)
    }
}

/// Map a modifier token to a [`KeyModifiers`] flag, accepting the same aliases
/// as `MODIFIER_ALIASES` in `parse.ts`.
fn modifier_for(token: &str) -> Option<KeyModifiers> {
    match token {
        "ctrl" | "control" => Some(KeyModifiers::CONTROL),
        "shift" => Some(KeyModifiers::SHIFT),
        "alt" | "option" | "opt" => Some(KeyModifiers::ALT),
        "cmd" | "command" | "meta" | "super" | "win" => Some(KeyModifiers::SUPER),
        _ => None,
    }
}

/// Map a base-key token to a [`KeyCode`], applying the same `KEY_ALIASES`
/// normalization (`return`→`enter`, `esc`→`escape`, …) as `parse.ts`.
fn base_code_for(token: &str) -> Option<KeyCode> {
    let normalized = normalize_key(token);
    let code = match normalized.as_str() {
        "enter" => KeyCode::Enter,
        "escape" => KeyCode::Esc,
        "tab" => KeyCode::Tab,
        "backspace" => KeyCode::Backspace,
        "delete" => KeyCode::Delete,
        "insert" => KeyCode::Insert,
        "up" => KeyCode::Up,
        "down" => KeyCode::Down,
        "left" => KeyCode::Left,
        "right" => KeyCode::Right,
        "pageup" => KeyCode::PageUp,
        "pagedown" => KeyCode::PageDown,
        "home" => KeyCode::Home,
        "end" => KeyCode::End,
        "space" => KeyCode::Char(' '),
        other => return char_or_function(other),
    };
    Some(code)
}

/// Handle the open-ended bases: function keys (`f1`..`f24`) and single
/// printable characters. Anything else is unrepresentable and rejected.
fn char_or_function(token: &str) -> Option<KeyCode> {
    if let Some(rest) = token.strip_prefix('f') {
        if !rest.is_empty() {
            if let Ok(n) = rest.parse::<u8>() {
                if (1..=24).contains(&n) {
                    return Some(KeyCode::F(n));
                }
            }
        }
    }
    let mut chars = token.chars();
    let first = chars.next()?;
    if chars.next().is_none() {
        Some(KeyCode::Char(first))
    } else {
        None
    }
}

/// Apply `KEY_ALIASES` from `parse.ts`.
fn normalize_key(raw: &str) -> String {
    match raw {
        "return" => "enter",
        "esc" => "escape",
        "del" => "delete",
        "ins" => "insert",
        "page_up" | "pgup" => "pageup",
        "page_down" | "pgdn" => "pagedown",
        other => other,
    }
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_plain_letter() {
        assert_eq!(parse_key("q"), Some(KeyChord::new(KeyCode::Char('q'))));
    }

    #[test]
    fn lowercases_base_key() {
        assert_eq!(parse_key("Q"), Some(KeyChord::new(KeyCode::Char('q'))));
    }

    #[test]
    fn parses_single_modifier() {
        assert_eq!(
            parse_key("ctrl+s"),
            Some(KeyChord::with_mods(
                KeyCode::Char('s'),
                KeyModifiers::CONTROL
            ))
        );
    }

    #[test]
    fn parses_shift_tab() {
        assert_eq!(
            parse_key("shift+tab"),
            Some(KeyChord::with_mods(KeyCode::Tab, KeyModifiers::SHIFT))
        );
    }

    #[test]
    fn modifier_order_is_irrelevant() {
        assert_eq!(parse_key("ctrl+shift+f"), parse_key("shift+ctrl+f"));
    }

    #[test]
    fn modifier_aliases() {
        assert_eq!(parse_key("control+a"), parse_key("ctrl+a"));
        assert_eq!(parse_key("option+a"), parse_key("alt+a"));
        assert_eq!(parse_key("opt+a"), parse_key("alt+a"));
        assert_eq!(parse_key("command+a"), parse_key("cmd+a"));
        assert_eq!(parse_key("meta+a"), parse_key("cmd+a"));
        assert_eq!(parse_key("super+a"), parse_key("cmd+a"));
        assert_eq!(parse_key("win+a"), parse_key("cmd+a"));
    }

    #[test]
    fn cmd_maps_to_super() {
        assert_eq!(
            parse_key("cmd+v"),
            Some(KeyChord::with_mods(KeyCode::Char('v'), KeyModifiers::SUPER))
        );
    }

    #[test]
    fn named_keys() {
        assert_eq!(parse_key("escape"), Some(KeyChord::new(KeyCode::Esc)));
        assert_eq!(parse_key("enter"), Some(KeyChord::new(KeyCode::Enter)));
        assert_eq!(parse_key("space"), Some(KeyChord::new(KeyCode::Char(' '))));
        assert_eq!(parse_key("up"), Some(KeyChord::new(KeyCode::Up)));
        assert_eq!(parse_key("down"), Some(KeyChord::new(KeyCode::Down)));
        assert_eq!(parse_key("left"), Some(KeyChord::new(KeyCode::Left)));
        assert_eq!(parse_key("right"), Some(KeyChord::new(KeyCode::Right)));
        assert_eq!(parse_key("pageup"), Some(KeyChord::new(KeyCode::PageUp)));
        assert_eq!(
            parse_key("pagedown"),
            Some(KeyChord::new(KeyCode::PageDown))
        );
        assert_eq!(parse_key("home"), Some(KeyChord::new(KeyCode::Home)));
        assert_eq!(parse_key("end"), Some(KeyChord::new(KeyCode::End)));
        assert_eq!(
            parse_key("backspace"),
            Some(KeyChord::new(KeyCode::Backspace))
        );
    }

    #[test]
    fn key_aliases() {
        assert_eq!(parse_key("esc"), parse_key("escape"));
        assert_eq!(parse_key("return"), parse_key("enter"));
        assert_eq!(parse_key("del"), parse_key("delete"));
        assert_eq!(parse_key("ins"), parse_key("insert"));
        assert_eq!(parse_key("pgup"), parse_key("pageup"));
        assert_eq!(parse_key("page_up"), parse_key("pageup"));
        assert_eq!(parse_key("pgdn"), parse_key("pagedown"));
        assert_eq!(parse_key("page_down"), parse_key("pagedown"));
    }

    #[test]
    fn function_keys() {
        assert_eq!(parse_key("f1"), Some(KeyChord::new(KeyCode::F(1))));
        assert_eq!(parse_key("f12"), Some(KeyChord::new(KeyCode::F(12))));
        // Out of range falls back to the char path, which rejects "f25".
        assert_eq!(parse_key("f25"), None);
    }

    #[test]
    fn malformed_returns_none() {
        assert_eq!(parse_key(""), None);
        assert_eq!(parse_key("   "), None);
        assert_eq!(parse_key("+"), None);
        assert_eq!(parse_key("ctrl+"), None);
        assert_eq!(parse_key("notamod+a"), None);
        assert_eq!(parse_key("nope"), None);
    }

    #[test]
    fn whitespace_around_tokens_is_trimmed() {
        assert_eq!(parse_key("  ctrl + s  "), parse_key("ctrl+s"));
    }

    #[test]
    fn parses_chord_sequence() {
        let seq = parse_sequence("escape escape").unwrap();
        assert_eq!(seq, vec![KeyChord::new(KeyCode::Esc); 2]);
    }

    #[test]
    fn parses_leader_chord_sequence() {
        let seq = parse_sequence("ctrl+k ctrl+s").unwrap();
        assert_eq!(
            seq,
            vec![
                KeyChord::with_mods(KeyCode::Char('k'), KeyModifiers::CONTROL),
                KeyChord::with_mods(KeyCode::Char('s'), KeyModifiers::CONTROL),
            ]
        );
    }

    #[test]
    fn sequence_rejects_malformed_element() {
        assert_eq!(parse_sequence("escape notamod+x"), None);
        assert_eq!(parse_sequence(""), None);
        assert_eq!(parse_sequence("   "), None);
    }

    // --- from_event normalization (the shift+letter matching bug) -----------

    /// Legacy terminals deliver Shift+O as the uppercase char *with* the SHIFT
    /// bit set. It must normalize to the same chord `parse_key("shift+o")`
    /// produces, otherwise the binding never fires.
    #[test]
    fn from_event_uppercase_letter_with_shift_matches_declared_shift_binding() {
        use ratatui::crossterm::event::KeyEvent;
        let event = KeyEvent::new(KeyCode::Char('O'), KeyModifiers::SHIFT);
        assert_eq!(KeyChord::from_event(event), parse_key("shift+o").unwrap());
    }

    /// The Kitty keyboard protocol's "report alternate keys" mode delivers
    /// Shift+O as the shifted char with SHIFT *cleared*. It must still
    /// normalize to `shift+o` so the same binding fires under either terminal.
    #[test]
    fn from_event_uppercase_letter_without_shift_modifier_still_matches() {
        use ratatui::crossterm::event::KeyEvent;
        let event = KeyEvent::new(KeyCode::Char('O'), KeyModifiers::NONE);
        assert_eq!(KeyChord::from_event(event), parse_key("shift+o").unwrap());
    }

    /// A plain lowercase letter is left untouched so plain-letter bindings
    /// (e.g. `"o"`) keep matching and never get a phantom SHIFT.
    #[test]
    fn from_event_plain_letter_is_unchanged() {
        use ratatui::crossterm::event::KeyEvent;
        let event = KeyEvent::new(KeyCode::Char('o'), KeyModifiers::NONE);
        assert_eq!(KeyChord::from_event(event), parse_key("o").unwrap());
        assert_eq!(
            KeyChord::from_event(event),
            KeyChord::new(KeyCode::Char('o'))
        );
    }

    /// Modifier chords on a letter pass through, and an uppercase letter that
    /// also carries CONTROL keeps CONTROL while gaining the canonical SHIFT.
    #[test]
    fn from_event_preserves_other_modifiers() {
        use ratatui::crossterm::event::KeyEvent;
        let ctrl_s = KeyEvent::new(KeyCode::Char('s'), KeyModifiers::CONTROL);
        assert_eq!(KeyChord::from_event(ctrl_s), parse_key("ctrl+s").unwrap());

        let ctrl_shift_r = KeyEvent::new(
            KeyCode::Char('R'),
            KeyModifiers::CONTROL | KeyModifiers::SHIFT,
        );
        assert_eq!(
            KeyChord::from_event(ctrl_shift_r),
            parse_key("ctrl+shift+r").unwrap()
        );
    }

    #[test]
    fn from_event_back_tab_matches_shift_tab_binding() {
        // Legacy `CSI Z` and CSI-u both arrive as `BackTab`, with or without SHIFT.
        for modifiers in [KeyModifiers::SHIFT, KeyModifiers::NONE] {
            let event = KeyEvent::new(KeyCode::BackTab, modifiers);
            assert_eq!(KeyChord::from_event(event), parse_key("shift+tab").unwrap());
        }
    }
}
