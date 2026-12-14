//! Project-local prompt input history for the Rust TUI (#4051).
//!
//! Submitted prompts are appended to
//! `<project>/.burin/input-history.ndjson`, one JSON-encoded string per line so
//! multiline prompts round-trip intact. The composer reads this store for
//! Up/Down recall and the Ctrl+R reverse-search overlay. Every operation is
//! best-effort: an IO error never propagates to the caller (recall/search is a
//! convenience, never a hard dependency).
//!
//! Entries are stored chronologically — oldest first, newest last — mirroring
//! shell history files. `load` keeps at most the last `cap` entries; `append`
//! skips empty/whitespace-only lines and consecutive duplicates (shell
//! semantics) and compacts the file once it grows past `~2 * cap` lines.
//!
//! Prompts routinely carry secrets a user pasted into the composer, so the file
//! is private project state: created owner-only and repaired in place on every
//! write. That policy is not expressed here — it belongs to
//! [`crate::private_state`], which owns it for every `.burin/` writer (#5747).

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

/// Default number of prompts retained per project. Consumers pass this to
/// [`load`]/[`append`]; kept here as the single source of truth.
pub const HISTORY_CAP: usize = 1000;

/// The project-local prompt-history file. Mirrors
/// `session_catalog::conversations_dir`: chat/session assets live under
/// `<projectRoot>/.burin`, so history is project-local, not machine-global.
pub fn input_history_path(project_root: &str) -> PathBuf {
    Path::new(project_root)
        .join(".burin")
        .join("input-history.ndjson")
}

/// An in-memory snapshot of a project's prompt history, oldest first / newest
/// last.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InputHistory {
    entries: Vec<String>,
}

impl InputHistory {
    /// Build a history from an in-memory list, oldest first / newest last.
    /// Used by hosts that seed history from a non-file source and by tests.
    pub fn from_entries(entries: Vec<String>) -> Self {
        Self { entries }
    }

    /// The stored prompts, oldest first / newest last.
    pub fn entries(&self) -> &[String] {
        &self.entries
    }

    /// True when no prompts have been recorded.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Number of stored prompts.
    pub fn len(&self) -> usize {
        self.entries.len()
    }
}

/// Load the project's prompt history, keeping at most the last `cap` entries.
/// A missing file, unreadable file, or malformed lines degrade to an empty (or
/// partial) history rather than erroring.
pub fn load(project_root: &str, cap: usize) -> InputHistory {
    let path = input_history_path(project_root);
    let Ok(raw) = burin_tui_durable_file::read_to_string(&path) else {
        return InputHistory::default();
    };
    let mut entries: Vec<String> = raw
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                return None;
            }
            // Each line is one JSON-encoded string; drop anything that does not
            // parse so a partially-corrupt file still yields usable history.
            serde_json::from_str::<String>(trimmed).ok()
        })
        .collect();
    if cap > 0 && entries.len() > cap {
        let start = entries.len() - cap;
        entries.drain(0..start);
    }
    InputHistory { entries }
}

/// Append `line` to the project's prompt history. No-op for empty/whitespace or
/// a line identical to the most recent entry (consecutive-dedup). Creates
/// `.burin/` if needed and compacts the file once it exceeds `~2 * cap` lines.
/// Best-effort: IO errors are swallowed.
pub fn append(project_root: &str, line: &str, cap: usize) {
    if line.trim().is_empty() {
        return;
    }
    // Consecutive-dedup against the most recent recorded prompt.
    let existing = load(project_root, cap.saturating_mul(2).max(cap));
    if existing.entries.last().map(String::as_str) == Some(line) {
        return;
    }

    let path = input_history_path(project_root);
    let Some(dir) = path.parent() else {
        return;
    };
    if fs::create_dir_all(dir).is_err() {
        return;
    }
    let Ok(encoded) = serde_json::to_string(line) else {
        return;
    };
    // A previous run killed mid-write can leave a final line with no newline
    // terminator. Appending straight onto it would fuse the truncated fragment
    // and this prompt into one unparseable line, silently costing the user
    // *this* prompt on top of the interrupted one. Close the dangling line
    // first; `load` then drops only the fragment.
    let needs_newline_first = burin_tui_durable_file::read(&path)
        .ok()
        .and_then(|bytes| bytes.last().copied())
        .is_some_and(|last| last != b'\n');
    let payload = if needs_newline_first {
        format!("\n{encoded}\n")
    } else {
        format!("{encoded}\n")
    };

    let appended = crate::private_state::open_private_append(&path)
        .and_then(|mut file| file.write_all(payload.as_bytes()))
        .is_ok();
    if !appended {
        return;
    }

    // Compact opportunistically: rewrite the file down to the last `cap` lines
    // once it has grown to roughly twice that, so it never grows unbounded but
    // we still amortize the rewrite cost.
    if cap == 0 {
        return;
    }
    if let Ok(raw) = burin_tui_durable_file::read_to_string(&path) {
        let kept: Vec<&str> = raw.lines().filter(|line| !line.trim().is_empty()).collect();
        if kept.len() > cap.saturating_mul(2) {
            let start = kept.len().saturating_sub(cap);
            let compacted = kept[start..].join("\n");
            // Atomic, not a truncating rewrite: this replaces the user's whole
            // prompt history, so an interruption partway through a plain
            // truncate-and-write loses every prompt they have ever typed.
            let _ = crate::private_state::write_private_atomic(
                &path,
                format!("{compacted}\n").as_bytes(),
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn root(dir: &tempfile::TempDir) -> String {
        dir.path().to_string_lossy().into_owned()
    }

    #[test]
    fn path_is_project_local_under_dot_burin() {
        let path = input_history_path("/tmp/proj");
        assert!(path.ends_with(".burin/input-history.ndjson"));
        assert!(path.starts_with("/tmp/proj"));
    }

    #[test]
    fn missing_file_loads_empty() {
        let dir = tempdir().expect("tempdir");
        let history = load(&root(&dir), HISTORY_CAP);
        assert!(history.is_empty());
        assert_eq!(history.entries(), &[] as &[String]);
    }

    #[test]
    fn append_then_load_roundtrips_in_order() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "first", HISTORY_CAP);
        append(&root, "second", HISTORY_CAP);
        append(&root, "third", HISTORY_CAP);
        let history = load(&root, HISTORY_CAP);
        assert_eq!(history.entries(), &["first", "second", "third"]);
    }

    #[test]
    fn empty_and_whitespace_lines_are_skipped() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "", HISTORY_CAP);
        append(&root, "   \n\t ", HISTORY_CAP);
        append(&root, "real", HISTORY_CAP);
        assert_eq!(load(&root, HISTORY_CAP).entries(), &["real"]);
    }

    #[test]
    fn consecutive_duplicates_are_deduped() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "same", HISTORY_CAP);
        append(&root, "same", HISTORY_CAP);
        append(&root, "other", HISTORY_CAP);
        append(&root, "same", HISTORY_CAP);
        // Non-consecutive repeats are kept; only back-to-back ones collapse.
        assert_eq!(
            load(&root, HISTORY_CAP).entries(),
            &["same", "other", "same"]
        );
    }

    #[test]
    fn multiline_prompts_round_trip_intact() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        let prompt = "line one\nline two\n\tindented three";
        append(&root, prompt, HISTORY_CAP);
        let history = load(&root, HISTORY_CAP);
        assert_eq!(history.entries(), &[prompt.to_string()]);
    }

    #[test]
    fn load_keeps_only_the_last_cap_entries() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        for index in 0..10 {
            append(&root, &format!("prompt-{index}"), HISTORY_CAP);
        }
        let history = load(&root, 3);
        assert_eq!(history.entries(), &["prompt-7", "prompt-8", "prompt-9"]);
    }

    #[test]
    fn append_compacts_when_file_exceeds_twice_cap() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        let cap = 4;
        for index in 0..20 {
            append(&root, &format!("p-{index}"), cap);
        }
        // On disk the file is compacted to at most ~2*cap lines.
        let raw = fs::read_to_string(input_history_path(&root)).expect("read");
        let line_count = raw.lines().filter(|line| !line.trim().is_empty()).count();
        assert!(
            line_count <= cap * 2,
            "expected <= {} lines after compaction, got {line_count}",
            cap * 2
        );
        // The most recent prompts survive compaction.
        let history = load(&root, cap);
        assert_eq!(history.entries().last().map(String::as_str), Some("p-19"));
    }

    /// Prompts carry whatever the user pasted into the composer, including
    /// secrets, so the store must never be readable by other accounts on a
    /// shared machine.
    #[cfg(unix)]
    #[test]
    fn history_file_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "export TOKEN=hunter2", HISTORY_CAP);
        let mode = fs::metadata(input_history_path(&root))
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600, "history must not be group/world readable");
    }

    /// A file an earlier build created world-readable is repaired on the next
    /// write rather than staying exposed for the life of the project.
    #[cfg(unix)]
    #[test]
    fn append_repairs_a_world_readable_history_file() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "first", HISTORY_CAP);
        let path = input_history_path(&root);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).expect("loosen");

        append(&root, "second", HISTORY_CAP);

        let mode = fs::metadata(&path).expect("metadata").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        // Repairing permissions must not cost the user their history.
        assert_eq!(load(&root, HISTORY_CAP).entries(), &["first", "second"]);
    }

    /// Compaction rewrites the whole file; the rewrite must not reintroduce
    /// default permissions.
    #[cfg(unix)]
    #[test]
    fn compaction_keeps_the_file_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        let cap = 3;
        for index in 0..20 {
            append(&root, &format!("p-{index}"), cap);
        }
        let mode = fs::metadata(input_history_path(&root))
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }

    /// A truncated final line (process killed mid-write) must not cost the
    /// entries that were already durable, and the next append must still work.
    #[test]
    fn a_truncated_trailing_line_does_not_brick_the_store() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "kept-one", HISTORY_CAP);
        append(&root, "kept-two", HISTORY_CAP);
        let path = input_history_path(&root);
        // Simulate a partial write: a JSON string with no closing quote.
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .expect("open");
        write!(file, "\"half-writ").expect("write partial");
        drop(file);

        assert_eq!(
            load(&root, HISTORY_CAP).entries(),
            &["kept-one", "kept-two"]
        );
        append(&root, "kept-three", HISTORY_CAP);
        assert_eq!(
            load(&root, HISTORY_CAP).entries(),
            &["kept-one", "kept-two", "kept-three"]
        );
    }

    #[test]
    fn corrupt_lines_are_dropped_on_load() {
        let dir = tempdir().expect("tempdir");
        let root = root(&dir);
        append(&root, "good-one", HISTORY_CAP);
        // Inject a malformed line, then a valid one.
        let path = input_history_path(&root);
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .expect("open");
        writeln!(file, "{{not json").expect("write junk");
        drop(file);
        append(&root, "good-two", HISTORY_CAP);
        assert_eq!(
            load(&root, HISTORY_CAP).entries(),
            &["good-one", "good-two"]
        );
    }
}
