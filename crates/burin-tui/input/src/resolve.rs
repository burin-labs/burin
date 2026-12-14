//! Chord-resolution state machine.
//!
//! Keys arrive one at a time. A key that completes a binding's sequence fires
//! that binding's command; a key that is a strict prefix of one or more longer
//! sequences leaves the resolver *pending* (partial chord); a key that matches
//! nothing resets the pending state.
//!
//! A partial chord expires. Without that, a leader key pressed by accident
//! stays armed forever and silently eats whatever the person types next, which
//! became a live defect the moment `ctrl+x` became a real prefix. The expiry is
//! evaluated when the next key arrives, which is the only moment it can matter,
//! so no timer thread is needed. [`ChordResolver::resolve_at`] takes the
//! instant explicitly and keeps the state machine deterministic and testable;
//! [`ChordResolver::resolve`] reads the clock for callers that do not care.

use std::time::{Duration, Instant};

use crate::keymap::KeyMap;
use crate::parse::KeyChord;

/// How long a partial chord stays armed.
///
/// Long enough for a deliberate two-key sequence typed by a person, short
/// enough that a stray leader press cannot swallow a keystroke seconds later.
/// Matches the interval terminal editors settle on for the same problem.
pub const CHORD_TIMEOUT: Duration = Duration::from_secs(1);

/// Outcome of feeding one key to the resolver.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Resolved {
    /// The key completed a binding; this command should fire. The pending
    /// buffer is cleared.
    Command(String),
    /// The key extended a partial chord; more keys are needed. The buffer
    /// holds the keys seen so far.
    Partial,
    /// The key matched no binding (and no chord prefix). The buffer is reset.
    None,
}

/// Stateful resolver over a [`KeyMap`]. Holds the in-progress chord prefix.
#[derive(Debug)]
pub struct ChordResolver<'a> {
    keymap: &'a KeyMap,
    pending: Vec<KeyChord>,
    /// When the buffered prefix was last extended. `None` when nothing is
    /// buffered.
    pending_since: Option<Instant>,
}

impl<'a> ChordResolver<'a> {
    /// A fresh resolver with an empty pending buffer.
    pub fn new(keymap: &'a KeyMap) -> Self {
        Self {
            keymap,
            pending: Vec::new(),
            pending_since: None,
        }
    }

    /// True while a partial chord is buffered.
    pub fn is_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    /// Drop any buffered partial chord. The event loop calls this on a chord
    /// timeout or when an intervening event should abort the chord.
    pub fn reset(&mut self) {
        self.pending.clear();
        self.pending_since = None;
    }

    /// Feed one key. Returns the resolution and updates the pending buffer.
    ///
    /// Resolution order, given the candidate prefix `pending + key`:
    ///   1. If the prefix is a strict prefix of some *longer* sequence → stay
    ///      pending. Leader-key semantics: a key that could still complete a
    ///      longer chord wins over an exact shorter match, so the longer chord
    ///      stays reachable (this is how VS Code resolves `ctrl+k` when both
    ///      `ctrl+k` and `ctrl+k ctrl+s` are bound, and how the Esc-Esc chord
    ///      stays reachable even though Esc alone is bound).
    ///   2. Else if the prefix exactly equals a binding's full sequence → fire
    ///      it and clear the buffer.
    ///   3. Else → reset and report `None`. If a chord was pending, reconsider
    ///      this key on its own first, so a dead-ended chord doesn't swallow
    ///      an otherwise-valid keystroke (the dispatcher's walk-back-then-
    ///      reconsider behavior).
    pub fn resolve(&mut self, key: KeyChord) -> Resolved {
        self.resolve_at(key, Instant::now())
    }

    /// [`Self::resolve`] with the clock supplied, so chord expiry is testable
    /// without sleeping.
    pub fn resolve_at(&mut self, key: KeyChord, now: Instant) -> Resolved {
        // A prefix older than the timeout is abandoned before this key is
        // considered, so a stray leader press cannot swallow a keystroke that
        // arrives seconds later.
        if self
            .pending_since
            .is_some_and(|since| now.duration_since(since) >= CHORD_TIMEOUT)
        {
            self.reset();
        }
        self.pending.push(key);
        self.pending_since = Some(now);
        let candidate = self.pending.clone();

        if self.has_longer_with_prefix(&candidate) {
            return Resolved::Partial;
        }
        if let Some(command) = self.exact_match(&candidate) {
            self.reset();
            return Resolved::Command(command);
        }

        // The candidate dead-ends. Reset, then reconsider this key on its own
        // so a stale pending prefix doesn't eat a fresh valid keystroke.
        self.reset();
        if candidate.len() > 1 {
            return self.resolve_at(key, now);
        }
        Resolved::None
    }

    /// A binding whose full sequence equals `candidate`, if any. Last-loaded
    /// wins, matching [`KeyMap::command_for_key`].
    fn exact_match(&self, candidate: &[KeyChord]) -> Option<String> {
        self.keymap
            .bindings()
            .iter()
            .rev()
            .find(|b| b.sequence.as_slice() == candidate)
            .map(|b| b.command.clone())
    }

    /// True if some binding's sequence strictly starts with `candidate` (i.e.
    /// `candidate` is a proper prefix), meaning more keys could complete it.
    fn has_longer_with_prefix(&self, candidate: &[KeyChord]) -> bool {
        self.keymap
            .bindings()
            .iter()
            .any(|b| b.sequence.len() > candidate.len() && b.sequence.starts_with(candidate))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keymap::{KeyMap, KeybindingEntry};
    use ratatui::crossterm::event::{KeyCode, KeyModifiers};

    fn ctrl(c: char) -> KeyChord {
        KeyChord::with_mods(KeyCode::Char(c), KeyModifiers::CONTROL)
    }

    fn esc() -> KeyChord {
        KeyChord::new(KeyCode::Esc)
    }

    /// A keymap with a single-key binding plus a two-key chord, for the
    /// partial/complete/miss tests.
    fn chord_map() -> KeyMap {
        KeyMap::with_user_entries(&[
            KeybindingEntry {
                key: "escape".to_string(),
                command: "-tui.cancel".to_string(),
                when: None,
            },
            KeybindingEntry {
                key: "ctrl+k".to_string(),
                command: "-tui.openFeedbackModal".to_string(),
                when: None,
            },
            KeybindingEntry {
                key: "escape escape".to_string(),
                command: "tui.openSessionOverview".to_string(),
                when: None,
            },
            KeybindingEntry {
                key: "ctrl+k ctrl+s".to_string(),
                command: "tui.copyLastAssistantMessage".to_string(),
                when: None,
            },
        ])
    }

    #[test]
    fn single_key_fires_immediately() {
        let map = KeyMap::defaults();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(
            resolver.resolve(ctrl('c')),
            Resolved::Command("tui.exit".to_string())
        );
        assert!(!resolver.is_pending());
    }

    #[test]
    fn miss_returns_none_and_resets() {
        // `ctrl+b` is unbound in the shipped keymap and is not the first key of
        // any chord, so it is a true miss. `ctrl+x` used to stand here and no
        // longer can: it leads `ctrl+x ctrl+e` and `ctrl+x ctrl+t`, so pressing
        // it is now a pending leader rather than a miss.
        let map = KeyMap::defaults();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(
            resolver.resolve(KeyChord::with_mods(
                KeyCode::Char('b'),
                KeyModifiers::CONTROL
            )),
            Resolved::None
        );
        assert!(!resolver.is_pending());
    }

    #[test]
    fn the_default_chord_leader_is_pending_rather_than_a_miss() {
        // The negative control for the test above: if `ctrl+x` ever stopped
        // leading a chord, that test would still pass while the chord feature
        // was gone.
        let map = KeyMap::defaults();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(resolver.resolve(ctrl('x')), Resolved::Partial);
        assert!(resolver.is_pending());
    }

    #[test]
    fn partial_then_complete_fires_chord() {
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        // First Esc: prefix of "escape escape" → partial.
        assert_eq!(resolver.resolve(esc()), Resolved::Partial);
        assert!(resolver.is_pending());
        // Second Esc: completes the chord.
        assert_eq!(
            resolver.resolve(esc()),
            Resolved::Command("tui.openSessionOverview".to_string())
        );
        assert!(!resolver.is_pending());
    }

    #[test]
    fn leader_chord_partial_then_complete() {
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(resolver.resolve(ctrl('k')), Resolved::Partial);
        assert_eq!(
            resolver.resolve(ctrl('s')),
            Resolved::Command("tui.copyLastAssistantMessage".to_string())
        );
    }

    #[test]
    fn partial_then_miss_resets_and_reconsiders_fresh_key() {
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        // Arm the escape chord.
        assert_eq!(resolver.resolve(esc()), Resolved::Partial);
        // ctrl+k does not extend "escape ..."; the chord resets and ctrl+k is
        // reconsidered on its own — it is a prefix of "ctrl+k ctrl+s", so we
        // land back in Partial (now armed on the leader chord).
        assert_eq!(resolver.resolve(ctrl('k')), Resolved::Partial);
        assert!(resolver.is_pending());
        // And it can still complete.
        assert_eq!(
            resolver.resolve(ctrl('s')),
            Resolved::Command("tui.copyLastAssistantMessage".to_string())
        );
    }

    #[test]
    fn partial_then_dead_end_returns_none() {
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(resolver.resolve(esc()), Resolved::Partial);
        // 'z' (no modifier) neither extends the escape chord nor matches any
        // binding on its own → None, buffer reset.
        assert_eq!(
            resolver.resolve(KeyChord::new(KeyCode::Char('z'))),
            Resolved::None
        );
        assert!(!resolver.is_pending());
    }

    #[test]
    fn explicit_reset_clears_pending() {
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        resolver.resolve(esc());
        assert!(resolver.is_pending());
        resolver.reset();
        assert!(!resolver.is_pending());
        // A subsequent single Esc is partial again (fresh chord attempt).
        assert_eq!(resolver.resolve(esc()), Resolved::Partial);
    }

    #[test]
    fn single_key_that_is_also_chord_prefix_stays_partial() {
        // When a key is only ever a chord prefix (no standalone binding), the
        // first press must be Partial, not None.
        let map = chord_map();
        let mut resolver = ChordResolver::new(&map);
        assert_eq!(resolver.resolve(ctrl('k')), Resolved::Partial);
    }

    #[test]
    fn a_stale_partial_chord_never_swallows_a_later_keystroke() {
        // The defect this timeout exists for: press a leader key, walk away,
        // come back and type. Before the expiry, the next key was consumed as
        // the second half of a chord nobody was still entering.
        let map = KeyMap::with_user_entries(&[
            KeybindingEntry {
                key: "ctrl+x ctrl+e".to_string(),
                command: "tui.prompt.launchEditor".to_string(),
                when: None,
            },
            KeybindingEntry {
                key: "ctrl+f".to_string(),
                command: "tui.openTranscriptSearch".to_string(),
                when: None,
            },
        ]);
        let mut resolver = ChordResolver::new(&map);
        let start = Instant::now();

        assert_eq!(resolver.resolve_at(ctrl('x'), start), Resolved::Partial);
        assert!(resolver.is_pending());

        let later = start + CHORD_TIMEOUT + Duration::from_millis(1);
        assert_eq!(
            resolver.resolve_at(ctrl('f'), later),
            Resolved::Command("tui.openTranscriptSearch".to_string()),
            "an expired prefix must not eat the next binding"
        );
        assert!(!resolver.is_pending());
    }

    #[test]
    fn a_chord_completed_inside_the_timeout_still_fires() {
        // The negative control for the test above. An expiry that fired too
        // eagerly would break the feature it was added to protect, and both
        // tests would still pass if only one existed.
        let map = KeyMap::with_user_entries(&[KeybindingEntry {
            key: "ctrl+x ctrl+e".to_string(),
            command: "tui.prompt.launchEditor".to_string(),
            when: None,
        }]);
        let mut resolver = ChordResolver::new(&map);
        let start = Instant::now();

        assert_eq!(resolver.resolve_at(ctrl('x'), start), Resolved::Partial);
        let soon = start + CHORD_TIMEOUT - Duration::from_millis(1);
        assert_eq!(
            resolver.resolve_at(ctrl('e'), soon),
            Resolved::Command("tui.prompt.launchEditor".to_string())
        );
    }

    #[test]
    fn the_timeout_is_measured_from_the_last_key_not_the_first() {
        // The command must be a real command id: `with_user_entries` drops an
        // entry naming an unknown command, which would leave this test
        // measuring the shipped two-key chord instead of a three-key one.
        let map = KeyMap::with_user_entries(&[KeybindingEntry {
            key: "ctrl+x ctrl+e ctrl+e".to_string(),
            command: "tui.transcript.openInEditor".to_string(),
            when: None,
        }]);
        let mut resolver = ChordResolver::new(&map);
        let start = Instant::now();
        let mid = start + CHORD_TIMEOUT - Duration::from_millis(1);
        let end = mid + CHORD_TIMEOUT - Duration::from_millis(1);

        assert_eq!(resolver.resolve_at(ctrl('x'), start), Resolved::Partial);
        assert_eq!(resolver.resolve_at(ctrl('e'), mid), Resolved::Partial);
        assert_eq!(
            resolver.resolve_at(ctrl('e'), end),
            Resolved::Command("tui.transcript.openInEditor".to_string()),
            "each key restarts the window, as in every editor that has chords"
        );
    }
}
