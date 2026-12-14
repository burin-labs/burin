//! Workspace lane outbox: the append-only coordination channel at
//! `.burin/lane-outbox.ndjson`.
//!
//! Dogfood lanes (and any standing charter that adopts the same protocol) append
//! one JSON object per line. A `type`/`kind` of `"ripcord"` is a terminal
//! declaration that the current task cannot complete without upstream action.
//! Lane mode consumes that signal at the next decision boundary so the
//! continuation loop cannot re-enter verification after an honest stop.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;

pub const OUTBOX_RELATIVE_PATH: &str = ".burin/lane-outbox.ndjson";

/// Why a ripcord ended the lane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RipcordStopReason {
    /// First new ripcord observed since the lane cursor advanced.
    BlockedUpstream,
    /// Identical ripcord text appeared twice — hard stop even if the first
    /// emission was not recognized as a stop.
    DuplicateText,
}

impl RipcordStopReason {
    /// The receipt wire value. Machine vocabulary, read by tooling — never put
    /// this in primary UI; use [`Self::describe`] there.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::BlockedUpstream => "blocked_upstream",
            Self::DuplicateText => "duplicate_ripcord",
        }
    }

    /// The same fact in plain product vocabulary, for a reader who has never
    /// met the outbox protocol.
    pub fn describe(self) -> &'static str {
        match self {
            Self::BlockedUpstream => "the lane reported it is blocked",
            Self::DuplicateText => "the lane reported the same block twice",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RipcordStop {
    pub topic: String,
    pub text: String,
    pub reason: RipcordStopReason,
}

/// Tracks how far into the outbox the lane has already consumed, plus ripcord
/// text frequencies for the duplicate-text hard stop.
#[derive(Clone, Debug, Default)]
pub struct OutboxCursor {
    lines_seen: usize,
    ripcord_text_counts: HashMap<String, u32>,
}

impl OutboxCursor {
    /// Seed counts from any pre-existing outbox without stopping. Historical
    /// ripcords from prior sessions must not kill a freshly started lane; they
    /// only arm the duplicate-text guard for a later identical emission.
    pub fn seed(project_root: &Path) -> Self {
        let mut cursor = Self::default();
        let Ok(raw) = fs::read_to_string(outbox_path(project_root)) else {
            return cursor;
        };
        for line in raw.lines() {
            cursor.lines_seen += 1;
            if let Some(entry) = parse_ripcord_line(line) {
                *cursor.ripcord_text_counts.entry(entry.text).or_insert(0) += 1;
            }
        }
        cursor
    }

    /// Inspect newly appended outbox lines. Returns the first terminal ripcord
    /// decision and always advances the cursor past every line that was read,
    /// so a missed recognition cannot leave the lane replaying the same bytes.
    pub fn scan_new(&mut self, project_root: &Path) -> Option<RipcordStop> {
        let Ok(raw) = fs::read_to_string(outbox_path(project_root)) else {
            return None;
        };
        let mut stop = None;
        for line in raw.lines().skip(self.lines_seen) {
            self.lines_seen += 1;
            let Some(entry) = parse_ripcord_line(line) else {
                continue;
            };
            let count = self
                .ripcord_text_counts
                .entry(entry.text.clone())
                .or_insert(0);
            *count += 1;
            if stop.is_some() {
                continue;
            }
            let reason = if *count >= 2 {
                RipcordStopReason::DuplicateText
            } else {
                RipcordStopReason::BlockedUpstream
            };
            stop = Some(RipcordStop {
                topic: entry.topic,
                text: entry.text,
                reason,
            });
        }
        stop
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct RipcordLine {
    topic: String,
    text: String,
}

pub fn outbox_path(project_root: &Path) -> PathBuf {
    project_root.join(OUTBOX_RELATIVE_PATH)
}

fn parse_ripcord_line(line: &str) -> Option<RipcordLine> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let value: Value = serde_json::from_str(trimmed).ok()?;
    let message_type = value
        .get("type")
        .or_else(|| value.get("kind"))
        .and_then(Value::as_str)?;
    if message_type != "ripcord" {
        return None;
    }
    // Optional schema, when present, must match so unrelated ndjson cannot
    // hijack the stop signal. Dogfood lines omit it.
    if let Some(schema) = value.get("schema").and_then(Value::as_str) {
        if schema != "burin.lane.outbox.v1" {
            return None;
        }
    }
    let text = value
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let topic = value
        .get("topic")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    Some(RipcordLine { topic, text })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_outbox(root: &Path, lines: &[&str]) {
        let path = outbox_path(root);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).expect("burin dir");
        }
        fs::write(path, lines.join("\n") + "\n").expect("outbox");
    }

    #[test]
    fn first_new_ripcord_is_blocked_upstream() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut cursor = OutboxCursor::seed(dir.path());
        write_outbox(
            dir.path(),
            &[
                r#"{"type":"status","topic":"t","text":"working"}"#,
                r#"{"type":"ripcord","topic":"upstream_red","text":"socket connect denied in sandbox"}"#,
            ],
        );
        let stop = cursor.scan_new(dir.path()).expect("stop");
        assert_eq!(stop.reason, RipcordStopReason::BlockedUpstream);
        assert_eq!(stop.topic, "upstream_red");
        assert!(cursor.scan_new(dir.path()).is_none());
    }

    #[test]
    fn kind_alias_and_schema_are_accepted() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut cursor = OutboxCursor::seed(dir.path());
        write_outbox(
            dir.path(),
            &[r#"{"schema":"burin.lane.outbox.v1","kind":"ripcord","topic":"t","text":"blocked"}"#],
        );
        let stop = cursor.scan_new(dir.path()).expect("stop");
        assert_eq!(stop.reason, RipcordStopReason::BlockedUpstream);
        assert_eq!(stop.text, "blocked");
    }

    #[test]
    fn identical_ripcord_text_twice_is_hard_stop() {
        let dir = tempfile::tempdir().expect("tempdir");
        let text = "verification impossible: upstream test red before my edits";
        write_outbox(
            dir.path(),
            &[&format!(
                r#"{{"type":"ripcord","topic":"t0","text":"{text}"}}"#
            )],
        );
        let mut cursor = OutboxCursor::seed(dir.path());
        let path = outbox_path(dir.path());
        use std::io::Write;
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .expect("append");
        writeln!(
            file,
            r#"{{"type":"ripcord","topic":"t0_retry","text":"{text}"}}"#
        )
        .expect("write");
        let stop = cursor.scan_new(dir.path()).expect("stop");
        assert_eq!(stop.reason, RipcordStopReason::DuplicateText);
        assert_eq!(stop.text, text);
    }

    #[test]
    fn non_ripcord_lines_do_not_stop_the_lane() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut cursor = OutboxCursor::seed(dir.path());
        write_outbox(
            dir.path(),
            &[
                r#"{"type":"claim","topic":"t","text":"claimed"}"#,
                r#"{"type":"delivery","topic":"t","text":"opened PR"}"#,
                "not json",
            ],
        );
        assert!(cursor.scan_new(dir.path()).is_none());
    }
}
