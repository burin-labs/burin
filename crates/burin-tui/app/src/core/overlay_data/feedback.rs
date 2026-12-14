use burin_tui_util::path_segment::is_safe_path_segment;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use burin_tui_util::secret_redaction::redact_secret_values;
use burin_tui_util::session_catalog::conversations_dir;
use serde_json::json;
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

const FEEDBACK_LOCK_STALE: Duration = Duration::from_secs(30);
const FEEDBACK_LOCK_TIMEOUT: Duration = Duration::from_secs(5);
const FEEDBACK_MAX_TEXT_CHARS: usize = 8_000;

/// Harsh rate limit: a session may record at most this many feedback entries
/// within the trailing window. Feedback is a human signal — a few high-signal
/// notes per session, not a firehose. Enforced off the persisted `ts` values in
/// the session's own `.feedback.jsonl`, so the limit holds across TUI restarts
/// and across surfaces (TUI + portal + IDE) that share the same file.
///
/// The defaults are deliberately strict. They can be loosened (or tightened)
/// per environment via `BURIN_FEEDBACK_RATE_MAX_IN_WINDOW`,
/// `BURIN_FEEDBACK_RATE_WINDOW_SECS`, and `BURIN_FEEDBACK_MIN_INTERVAL_SECS`,
/// which also lets tests and dogfooding scripts opt out of the wall-clock wait.
const FEEDBACK_RATE_MAX_IN_WINDOW: usize = 5;
const FEEDBACK_RATE_WINDOW_SECS: u64 = 60;
/// Minimum spacing between two consecutive feedback entries.
const FEEDBACK_MIN_INTERVAL_SECS: u64 = 3;

/// Resolved feedback rate-limit thresholds. Passed explicitly into the checker
/// so the policy is testable without touching process env (env is read exactly
/// once, in `append_feedback`).
#[derive(Clone, Copy, Debug)]
struct FeedbackRateLimit {
    max_in_window: usize,
    window: Duration,
    min_interval: Duration,
}

impl FeedbackRateLimit {
    /// Strict production defaults, with per-environment overrides via
    /// `BURIN_FEEDBACK_RATE_MAX_IN_WINDOW`, `BURIN_FEEDBACK_RATE_WINDOW_SECS`,
    /// and `BURIN_FEEDBACK_MIN_INTERVAL_SECS` (the last lets tests and
    /// dogfooding scripts skip the wall-clock wait).
    fn from_env() -> Self {
        Self {
            max_in_window: env_usize(
                "BURIN_FEEDBACK_RATE_MAX_IN_WINDOW",
                FEEDBACK_RATE_MAX_IN_WINDOW,
            ),
            window: Duration::from_secs(env_u64(
                "BURIN_FEEDBACK_RATE_WINDOW_SECS",
                FEEDBACK_RATE_WINDOW_SECS,
            )),
            min_interval: Duration::from_secs(env_u64(
                "BURIN_FEEDBACK_MIN_INTERVAL_SECS",
                FEEDBACK_MIN_INTERVAL_SECS,
            )),
        }
    }
}

fn env_u64(key: &str, fallback: u64) -> u64 {
    std::env::var(key)
        .ok()
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .unwrap_or(fallback)
}

fn env_usize(key: &str, fallback: usize) -> usize {
    std::env::var(key)
        .ok()
        .and_then(|raw| raw.trim().parse::<usize>().ok())
        .unwrap_or(fallback)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FeedbackPane {
    pub session_id: Option<String>,
    pub path: Option<PathBuf>,
    pub existing_count: usize,
    pub draft: String,
}

/// The transcript row a submitted note leaves behind.
///
/// It carries the note's running number, the minute it was written and the
/// start of its text, so the transcript alone shows how many notes a session
/// took and when (bc#8754). The minute is UTC because it is read off the
/// entry's own `ts`, which is what the feedback log and the portal show.
pub(crate) fn feedback_receipt(count: usize, kind: &str, ts: &str, text: &str) -> String {
    let minute = ts.get(11..16).unwrap_or("--:--");
    let label = if kind == "note" {
        burin_tui_util::localized_format!("Feedback {count}", count = count)
    } else {
        burin_tui_util::localized_format!("Feedback {count} ({kind})", count = count, kind = kind)
    };
    format!(
        "{label} recorded at {minute} UTC: {}",
        super::one_line_preview(text.trim())
    )
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FeedbackWrite {
    pub path: PathBuf,
    pub ts: String,
}

/// Point-in-time context captured alongside a feedback note so downstream
/// analysis (portal, the `analyze-burin-feedback` skill) can anchor the note to
/// what the user was looking at. The caller builds this from live surface state;
/// this module only serializes and redacts it. Fields a surface cannot supply
/// yet stay `None` — an honest null the reader can distinguish from "not
/// captured because the instrument is broken".
#[derive(Clone, Debug, Default, PartialEq)]
pub struct FeedbackContext {
    /// Compact snapshot of the moment feedback was recorded: the last few
    /// transcript messages, the status-bar text, and any non-terminal tool
    /// calls. Redacted before it is written.
    pub snapshot: Option<serde_json::Value>,
    /// Project-pinned harn runtime version (`.burin-version`/`.harn-version`),
    /// when resolvable.
    pub harn_version: Option<String>,
    /// Telemetry span id, when the surface tracks one. The interactive TUI does
    /// not expose a per-turn span today, so it stays `None` there.
    pub span_id: Option<String>,
    /// Stable Harn semantic node visible when the annotation was captured.
    pub node_id: Option<String>,
    /// Absolute path to a captured screenshot, when a surface provides one.
    pub screenshot_path: Option<String>,
}

pub fn feedback_pane(project_root: &str, session_id: Option<&str>, draft: &str) -> FeedbackPane {
    let Some(session_id) = session_id.filter(|id| is_safe_path_segment(id)) else {
        return FeedbackPane {
            draft: draft.trim().to_string(),
            ..FeedbackPane::default()
        };
    };
    let path = feedback_path(project_root, session_id);
    FeedbackPane {
        session_id: Some(session_id.to_string()),
        existing_count: count_nonempty_lines(&path),
        path: Some(path),
        draft: draft.trim().to_string(),
    }
}

pub fn append_feedback(
    project_root: &str,
    session_id: Option<&str>,
    kind: &str,
    text: &str,
    context: &FeedbackContext,
) -> Result<FeedbackWrite, String> {
    let text = text.trim();
    if text.is_empty() {
        return Err(
            burin_tui_util::localization::translate("Feedback text cannot be empty.").to_string(),
        );
    }
    if text.chars().count() > FEEDBACK_MAX_TEXT_CHARS {
        return Err(burin_tui_util::localized_format!(
            "Feedback text is too long; limit is {FEEDBACK_MAX_TEXT_CHARS} characters.",
            FEEDBACK_MAX_TEXT_CHARS = FEEDBACK_MAX_TEXT_CHARS
        ));
    }
    if !matches!(kind, "note" | "good" | "bad" | "wtf" | "bug" | "feature") {
        return Err(burin_tui_util::localized_format!(
            "Unknown feedback kind '{kind}'.",
            kind = kind
        ));
    }
    let text = redact_secret_values(text);
    let Some(session_id) = session_id.filter(|id| is_safe_path_segment(id)) else {
        return Err("No active safe session id yet; feedback is written per session.".to_string());
    };

    let dir = conversations_dir(project_root);
    burin_tui_util::burin_dir::ensure_project_burin_subdir(project_root, "conversations").map_err(
        |error| {
            burin_tui_util::localized_format!(
                "Could not create feedback directory: {error}",
                error = error
            )
        },
    )?;
    let path = dir.join(format!("{session_id}.feedback.jsonl"));
    let _lock = acquire_feedback_lock(&dir.join(format!("{session_id}.feedback.jsonl.lock")))?;
    let now = OffsetDateTime::now_utc();
    // Enforce the rate limit under the lock so the check and the append are
    // atomic against a concurrent writer on the same session file.
    enforce_feedback_rate_limit(&path, now, FeedbackRateLimit::from_env())?;
    let ts = now
        .format(&Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string());
    let entry = json!({
        "ts": ts,
        "session_id": session_id,
        "source": "tui",
        "kind": kind,
        "text": text,
        "snapshot": redact_feedback_snapshot(context.snapshot.as_ref()),
        "screenshot_path": context.screenshot_path.clone(),
        "burin_version": burin_tui_util::product_info::version(),
        "harn_version": context.harn_version.clone(),
        "pid": std::process::id(),
        "project_root": project_root,
        "span_id": context.span_id.clone(),
        "node_id": context.node_id.clone(),
    });
    let canonical_event_id = burin_tui_util::conversation_store::append_feedback_annotation(
        project_root,
        session_id,
        entry.clone(),
    )
    .map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not append canonical feedback: {error}",
            error = error
        )
    })?;
    let mut entry = entry;
    entry["canonical_event_id"] = json!(canonical_event_id);
    let mut file = burin_tui_util::private_state::open_private_append(&path).map_err(|error| {
        burin_tui_util::localized_format!("Could not open feedback log: {error}", error = error)
    })?;
    let line = serde_json::to_string(&entry).map_err(|error| {
        burin_tui_util::localized_format!("Could not encode feedback entry: {error}", error = error)
    })?;
    writeln!(file, "{line}").map_err(|error| {
        burin_tui_util::localized_format!("Could not append feedback: {error}", error = error)
    })?;
    Ok(FeedbackWrite { path, ts })
}

/// Redact a captured snapshot before persisting it. The snapshot embeds
/// transcript message text and tool-call previews, which can carry secrets, so
/// it goes through the same value redaction as the note body. A `None` snapshot
/// (surface did not capture one) persists as JSON `null`.
fn redact_feedback_snapshot(snapshot: Option<&serde_json::Value>) -> serde_json::Value {
    let Some(snapshot) = snapshot else {
        return serde_json::Value::Null;
    };
    let text = serde_json::to_string(snapshot).unwrap_or_default();
    let redacted = redact_secret_values(&text);
    serde_json::from_str(&redacted).unwrap_or(serde_json::Value::Null)
}

fn feedback_path(project_root: &str, session_id: &str) -> PathBuf {
    conversations_dir(project_root).join(format!("{session_id}.feedback.jsonl"))
}

fn count_nonempty_lines(path: &Path) -> usize {
    fs::read_to_string(path)
        .map(|raw| raw.lines().filter(|line| !line.trim().is_empty()).count())
        .unwrap_or(0)
}

/// Reject the write with a clear, actionable message when the session is over
/// its feedback rate budget. Reads the persisted `ts` values from the session's
/// own log — no extra state, survives restarts, shared across surfaces.
fn enforce_feedback_rate_limit(
    path: &Path,
    now: OffsetDateTime,
    limit: FeedbackRateLimit,
) -> Result<(), String> {
    let timestamps = recent_feedback_timestamps(path);
    if let Some(latest) = timestamps.last() {
        let since = now - *latest;
        let min_interval_secs = limit.min_interval.as_secs_f64();
        if min_interval_secs > 0.0
            && since.is_positive()
            && since < time::Duration::seconds_f64(min_interval_secs)
        {
            let wait = (min_interval_secs - since.as_seconds_f64()).ceil() as i64;
            return Err(burin_tui_util::localized_format!(
                "Slow down — that was less than {}s after your last feedback. Try again in ~{}s.",
                limit.min_interval.as_secs(),
                wait.max(1)
            ));
        }
    }
    let window_start = now - time::Duration::seconds_f64(limit.window.as_secs_f64());
    let in_window = timestamps.iter().filter(|ts| **ts > window_start).count();
    if in_window >= limit.max_in_window {
        return Err(burin_tui_util::localized_format!("Feedback rate limit hit: at most {} entries per {}s for this session. Take a breath and submit the most important note in a moment.",
            limit.max_in_window,
            limit.window.as_secs()));
    }
    Ok(())
}

/// Parse the `ts` field of every persisted feedback entry, in file order
/// (oldest first). Malformed lines are skipped defensively.
fn recent_feedback_timestamps(path: &Path) -> Vec<OffsetDateTime> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    raw.lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter_map(|value| {
            value
                .get("ts")
                .and_then(|ts| ts.as_str())
                .and_then(|ts| OffsetDateTime::parse(ts, &Rfc3339).ok())
        })
        .collect()
}

struct FeedbackLock {
    path: PathBuf,
}

impl Drop for FeedbackLock {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

fn acquire_feedback_lock(path: &Path) -> Result<FeedbackLock, String> {
    let start = Instant::now();
    loop {
        match OpenOptions::new().write(true).create_new(true).open(path) {
            Ok(_) => {
                return Ok(FeedbackLock {
                    path: path.to_path_buf(),
                })
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                if lock_is_stale(path) {
                    let _ = fs::remove_file(path);
                    continue;
                }
                if start.elapsed() > FEEDBACK_LOCK_TIMEOUT {
                    return Err(burin_tui_util::localized_format!(
                        "Feedback lockfile contention: {}",
                        path.display()
                    ));
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(error) => {
                return Err(burin_tui_util::localized_format!(
                    "Could not acquire feedback lock: {error}",
                    error = error
                ))
            }
        }
    }
}

fn lock_is_stale(path: &Path) -> bool {
    fs::metadata(path)
        .and_then(|metadata| metadata.modified())
        .and_then(|modified| modified.elapsed().map_err(std::io::Error::other))
        .map(|age| age > FEEDBACK_LOCK_STALE)
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn feedback_append_uses_portal_schema_and_lockfile() {
        let dir = tempfile::tempdir().unwrap();
        let write = append_feedback(
            &dir.path().to_string_lossy(),
            Some("session-1"),
            "good",
            "useful turn",
            &FeedbackContext::default(),
        )
        .expect("append");

        let raw = fs::read_to_string(&write.path).expect("feedback file");
        let entry: serde_json::Value = serde_json::from_str(raw.trim()).expect("json");
        assert_eq!(entry["session_id"], "session-1");
        assert_eq!(entry["source"], "tui");
        assert_eq!(entry["kind"], "good");
        assert_eq!(entry["text"], "useful turn");
        assert_eq!(entry["snapshot"], serde_json::Value::Null);
        assert_eq!(entry["canonical_event_id"], 1);
        let catalog = burin_tui_util::session_catalog::load_project_sessions(
            &dir.path().to_string_lossy(),
            10,
        )
        .expect("canonical catalog");
        assert_eq!(catalog.entries[0].id, "session-1");
        assert_eq!(catalog.entries[0].message_count, Some(1));
        assert!(!write.path.with_extension("jsonl.lock").exists());
    }

    #[test]
    fn feedback_append_persists_and_redacts_context_payload() {
        let dir = tempfile::tempdir().unwrap();
        let context = FeedbackContext {
            snapshot: Some(json!({
                "statusBar": "Working…",
                "lastMessages": [{ "role": "assistant", "text": "used FIREWORKS_API_KEY=fireworks-dotenv-secret" }],
                "pendingToolCalls": [{ "id": "run-1", "name": "run", "status": "running" }],
            })),
            harn_version: Some("0.10.9".to_string()),
            span_id: None,
            node_id: Some("node-1".to_string()),
            screenshot_path: None,
        };
        let write = append_feedback(
            &dir.path().to_string_lossy(),
            Some("session-ctx"),
            "note",
            "context please",
            &context,
        )
        .expect("append");

        let raw = fs::read_to_string(&write.path).expect("feedback file");
        let entry: serde_json::Value = serde_json::from_str(raw.trim()).expect("json");
        assert_eq!(entry["harn_version"], "0.10.9");
        assert_eq!(entry["node_id"], "node-1");
        assert_eq!(entry["snapshot"]["statusBar"], "Working…");
        assert_eq!(entry["snapshot"]["pendingToolCalls"][0]["name"], "run");
        // Secrets embedded in the captured snapshot are redacted, not persisted raw.
        assert_eq!(
            entry["snapshot"]["lastMessages"][0]["text"],
            "used FIREWORKS_API_KEY=[redacted]"
        );
        assert!(!raw.contains("fireworks-dotenv-secret"));
        // Honest nulls for context a surface did not supply.
        assert_eq!(entry["span_id"], serde_json::Value::Null);
        assert_eq!(entry["screenshot_path"], serde_json::Value::Null);
    }

    #[test]
    fn feedback_append_redacts_secret_values() {
        let dir = tempfile::tempdir().unwrap();
        let write = append_feedback(
            &dir.path().to_string_lossy(),
            Some("session-1"),
            "bug",
            "Tool echoed FIREWORKS_API_KEY=fireworks-dotenv-secret\\nAuthorization: Bearer provider-secret-key",
            &FeedbackContext::default(),
        )
        .expect("append");

        let raw = fs::read_to_string(&write.path).expect("feedback file");
        let entry: serde_json::Value = serde_json::from_str(raw.trim()).expect("json");
        let text = entry["text"].as_str().expect("feedback text");
        assert!(text.contains("FIREWORKS_API_KEY=[redacted]\\nAuthorization: Bearer [redacted]"));
        assert!(text.contains("Authorization: Bearer [redacted]"));
        assert!(!raw.contains("fireworks-dotenv-secret"));
        assert!(!raw.contains("provider-secret-key"));
    }

    fn write_feedback_line(path: &Path, ts: OffsetDateTime) {
        let line = json!({
            "ts": ts.format(&Rfc3339).unwrap(),
            "session_id": "session-1",
            "source": "tui",
            "kind": "note",
            "text": "prior",
        });
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        writeln!(file, "{line}").unwrap();
    }

    /// Default production thresholds, expressed without touching process env so
    /// these tests are hermetic and parallel-safe.
    fn default_limit() -> FeedbackRateLimit {
        FeedbackRateLimit {
            max_in_window: FEEDBACK_RATE_MAX_IN_WINDOW,
            window: Duration::from_secs(FEEDBACK_RATE_WINDOW_SECS),
            min_interval: Duration::from_secs(FEEDBACK_MIN_INTERVAL_SECS),
        }
    }

    #[test]
    fn feedback_rejects_when_too_soon_after_last_entry() {
        let dir = tempfile::tempdir().unwrap();
        let path =
            conversations_dir(&dir.path().to_string_lossy()).join("session-1.feedback.jsonl");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let now = OffsetDateTime::now_utc();
        // A feedback entry one second ago is inside the min-interval window.
        write_feedback_line(&path, now - time::Duration::seconds(1));

        let err = enforce_feedback_rate_limit(&path, now, default_limit()).expect_err("limited");
        assert!(err.contains("Slow down"), "unexpected message: {err}");
    }

    #[test]
    fn feedback_rejects_when_window_budget_exhausted() {
        let dir = tempfile::tempdir().unwrap();
        let path =
            conversations_dir(&dir.path().to_string_lossy()).join("session-1.feedback.jsonl");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        // Five recent entries (spaced past the min-interval but inside the
        // window) exhaust the per-window budget.
        let now = OffsetDateTime::now_utc();
        for offset in [50, 40, 30, 20, 10] {
            write_feedback_line(&path, now - time::Duration::seconds(offset));
        }

        let err = enforce_feedback_rate_limit(&path, now, default_limit()).expect_err("limited");
        assert!(err.contains("rate limit hit"), "unexpected message: {err}");
    }

    #[test]
    fn feedback_allows_write_after_window_clears() {
        let dir = tempfile::tempdir().unwrap();
        let path =
            conversations_dir(&dir.path().to_string_lossy()).join("session-1.feedback.jsonl");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let now = OffsetDateTime::now_utc();
        // An old entry well outside the window does not block a new write.
        write_feedback_line(&path, now - time::Duration::seconds(600));

        enforce_feedback_rate_limit(&path, now, default_limit())
            .expect("allowed after window clears");
    }

    #[test]
    fn feedback_rejects_unsafe_session_id() {
        let dir = tempfile::tempdir().unwrap();
        let err = append_feedback(
            &dir.path().to_string_lossy(),
            Some("../session"),
            "note",
            "note",
            &FeedbackContext::default(),
        )
        .expect_err("unsafe id");

        assert!(err.contains("No active safe session id"));
    }
}
