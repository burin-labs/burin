//! Default key bindings for the Rust TUI.
//!
//! Each tuple is `(key, command)`. Only command IDs backed by the Rust event
//! loop live here; modal-specific raw keys are handled directly by the app.

/// All default `(key_string, command_id)` bindings.
pub const DEFAULT_BINDINGS: &[(&str, &str)] = &[
    // Global.
    ("ctrl+c", "tui.exit"),
    ("escape", "tui.cancel"),
    ("ctrl+d", "tui.toggleDebug"),
    ("ctrl+i", "tui.openSessionOverview"),
    ("ctrl+o", "tui.copyLastAssistantMessage"),
    ("ctrl+f", "tui.openTranscriptSearch"),
    // Transcript density. `ctrl+o` is what Claude Code binds for the same
    // toggle and is unavailable here: it already copies the last assistant
    // message. `ctrl+t` is unclaimed, survives every terminal (unlike ctrl+h /
    // ctrl+i / ctrl+m, which arrive as Backspace / Tab / Enter, and unlike
    // ctrl+s / ctrl+q, which flow control eats), and is what Codex binds for
    // its transcript view.
    ("ctrl+t", "tui.transcript.cycleDensity"),
    ("ctrl+k", "tui.openFeedbackModal"),
    ("pageup", "tui.transcript.pageOlder"),
    ("pagedown", "tui.transcript.pageNewer"),
    // Prompt composer.
    ("shift+tab", "tui.prompt.cycleMode"),
    ("ctrl+v", "tui.prompt.paste"),
    ("cmd+v", "tui.prompt.paste"),
    ("ctrl+g", "tui.prompt.launchEditor"),
    // The readline-native spelling of the same thing (`edit-and-execute-command`
    // in bash, `/editor` in aider). The first multi-key default binding: the
    // chord machinery existed and had never been used by one.
    ("ctrl+x ctrl+e", "tui.prompt.launchEditor"),
    // Hand the rendered transcript to the editor or viewer, read-only. Same
    // `ctrl+x` family as editing the composer, so the prefix means "take this
    // somewhere else" in both cases.
    ("ctrl+x ctrl+t", "tui.transcript.openInEditor"),
    ("ctrl+r", "tui.prompt.historySearch"),
    ("ctrl+a", "tui.prompt.moveLineStart"),
    ("ctrl+e", "tui.prompt.moveLineEnd"),
    // `CSI 1;9D`/`1;9C` — what a terminal sends for cmd+arrow, and what some
    // terminals send for option+arrow under a "meta" mapping. Line start/end is
    // the macOS convention for cmd+arrow; binding it also stops the sequence
    // degrading silently into a single-character move (`#5722`).
    ("cmd+left", "tui.prompt.moveLineStart"),
    ("cmd+right", "tui.prompt.moveLineEnd"),
    ("ctrl+left", "tui.prompt.moveWordLeft"),
    ("alt+left", "tui.prompt.moveWordLeft"),
    ("alt+b", "tui.prompt.moveWordLeft"),
    ("ctrl+right", "tui.prompt.moveWordRight"),
    ("alt+right", "tui.prompt.moveWordRight"),
    ("alt+f", "tui.prompt.moveWordRight"),
    ("ctrl+w", "tui.prompt.deleteWordBefore"),
    ("ctrl+backspace", "tui.prompt.deleteWordBefore"),
    ("alt+backspace", "tui.prompt.deleteWordBefore"),
    ("ctrl+u", "tui.prompt.deleteToLineStart"),
    ("ctrl+z", "tui.prompt.undo"),
    ("cmd+z", "tui.prompt.undo"),
    ("ctrl+y", "tui.prompt.redo"),
    ("cmd+shift+z", "tui.prompt.redo"),
];

/// Every command ID the Rust TUI accepts in keybindings.
pub const ALL_COMMAND_IDS: &[&str] = &[
    "tui.exit",
    "tui.cancel",
    "tui.toggleDebug",
    "tui.openSessionOverview",
    "tui.copyLastAssistantMessage",
    "tui.openTranscriptSearch",
    "tui.transcript.cycleDensity",
    "tui.transcript.openInEditor",
    "tui.openFeedbackModal",
    "tui.transcript.pageOlder",
    "tui.transcript.pageNewer",
    "tui.prompt.cycleMode",
    "tui.prompt.paste",
    "tui.prompt.launchEditor",
    "tui.prompt.historySearch",
    "tui.prompt.moveLineStart",
    "tui.prompt.moveLineEnd",
    "tui.prompt.moveWordLeft",
    "tui.prompt.moveWordRight",
    "tui.prompt.deleteWordBefore",
    "tui.prompt.deleteToLineStart",
    "tui.prompt.undo",
    "tui.prompt.redo",
];

/// True if `command` is one of the known Rust TUI command IDs.
pub fn is_command_id(command: &str) -> bool {
    ALL_COMMAND_IDS.contains(&command)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parse::parse_sequence;
    use std::collections::HashMap;

    /// Two defaults claiming one key resolve by last-loaded-wins, which means
    /// the losing binding is dead and nothing says so. The audit that preceded
    /// the density work found no test guarding this at all.
    #[test]
    fn no_default_key_is_claimed_twice() {
        let mut claimed: HashMap<&str, &str> = HashMap::new();
        for (key, command) in DEFAULT_BINDINGS {
            if let Some(previous) = claimed.insert(key, command) {
                panic!("{key} is bound to both {previous} and {command}");
            }
        }
    }

    #[test]
    fn every_default_binding_names_a_known_command() {
        for (key, command) in DEFAULT_BINDINGS {
            assert!(
                is_command_id(command),
                "{key} names {command}, which is not in ALL_COMMAND_IDS and \
                 would be silently dropped"
            );
        }
    }

    #[test]
    fn every_default_binding_parses() {
        for (key, command) in DEFAULT_BINDINGS {
            assert!(
                parse_sequence(key).is_some(),
                "{key} ({command}) does not parse and would never fire"
            );
        }
    }

    #[test]
    fn no_command_id_is_listed_twice() {
        let mut seen: Vec<&str> = ALL_COMMAND_IDS.to_vec();
        seen.sort_unstable();
        let before = seen.len();
        seen.dedup();
        assert_eq!(before, seen.len(), "ALL_COMMAND_IDS has a duplicate");
    }

    /// A single-key binding that is also the first key of a longer chord costs
    /// that single key its immediacy: the resolver holds it pending, waiting
    /// for the rest. `ctrl+x` is deliberately unbound on its own for exactly
    /// this reason, and this test says so out loud.
    #[test]
    fn no_chord_prefix_is_also_bound_on_its_own() {
        let sequences: Vec<(&str, Vec<_>)> = DEFAULT_BINDINGS
            .iter()
            .filter_map(|(key, _)| parse_sequence(key).map(|seq| (*key, seq)))
            .collect();
        for (key, sequence) in &sequences {
            if sequence.len() != 1 {
                continue;
            }
            for (other_key, other) in &sequences {
                assert!(
                    !(other.len() > 1 && other.starts_with(sequence)),
                    "{key} is bound alone and is also the prefix of {other_key}, \
                     so pressing it would stall instead of firing"
                );
            }
        }
    }
}
