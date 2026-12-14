//! Local session-history retention (bc#7576).
//!
//! A project's local record holds the full text of every tool call and every
//! tool result: `.harn/session-store.sqlite`, the spooled tool output under
//! `.burin/tool-results/`, the edit diffs under `.burin/tool-diffs/`, and the
//! prompt history in `.burin/input-history.ndjson`. Credentials are redacted
//! before any of it is written and the directories are owner-only, but until
//! this module nothing ever removed any of it. Harn ships the retention
//! machinery (`RetentionPolicy` + `SessionStore::sweep_retention`); this is
//! its one production caller on the Rust surfaces.
//!
//! Two operations, one owner:
//!
//! - [`sweep_project`] applies the configured window at session start. It runs
//!   Harn's sweep against the session store and removes spooled files older
//!   than the same cutoff, then writes a receipt naming what it removed. A
//!   sweep that found nothing and a sweep that was disabled are different
//!   receipts, so an inert setting cannot pass for a tuned one.
//! - [`clear_project`] is "forget what you saw": it removes the whole local
//!   record for the project and writes the same receipt shape with
//!   `outcome: cleared`.
//!
//! The window lives at `tui.history.retentionDays` in `~/.burin/config.json`.
//! The Swift IDE applies its typed delta onto the raw document, so an added
//! nested key survives a round trip through the other writer.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use futures::executor::block_on;
use harn_session_store::{ListFilter, RetentionPolicy, SessionStore, SqliteSessionStore};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::burin_dir::ensure_project_burin_dir;
use crate::config_file::{self, ConfigFileError};
use crate::private_state::write_private_atomic;
use crate::session_catalog::{canonical_session_store_path, open_canonical_store_for_maintenance};
use crate::session_config::config_path;

const TUI_KEY: &str = "tui";
const HISTORY_KEY: &str = "history";

/// Finite by default. Thirty days keeps the "what did the agent do last
/// sprint" question answerable while bounding how long a machine's file
/// contents linger in a project it may have left behind.
pub const DEFAULT_RETENTION_DAYS: u32 = 30;

/// `retentionDays: 0` is the explicit opt-out: keep everything.
pub const KEEP_FOREVER: u32 = 0;

/// Where the last sweep or clear left its receipt, relative to the project.
pub const RECEIPT_RELATIVE_PATH: &str = ".burin/history-retention-receipt.json";

#[derive(Clone, Copy)]
enum AgeScopedArtifact {
    ToolResults,
    ToolDiffs,
    ConversationLogs,
}

const AGE_SCOPED_ARTIFACTS: [AgeScopedArtifact; 3] = [
    AgeScopedArtifact::ToolResults,
    AgeScopedArtifact::ToolDiffs,
    AgeScopedArtifact::ConversationLogs,
];

impl AgeScopedArtifact {
    const fn directory(self) -> &'static str {
        match self {
            Self::ToolResults => "tool-results",
            Self::ToolDiffs => "tool-diffs",
            Self::ConversationLogs => "logs",
        }
    }

    fn record_removed(self, receipt: &mut RetentionReceipt, removed: usize) {
        match self {
            Self::ToolResults => receipt.tool_results_removed = removed,
            Self::ToolDiffs => receipt.tool_diffs_removed = removed,
            Self::ConversationLogs => receipt.conversation_logs_removed = removed,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryRetentionConfig {
    /// Sessions and spooled tool output older than this are removed at the
    /// next session start. `0` keeps everything.
    #[serde(default = "default_retention_days")]
    pub retention_days: u32,
}

fn default_retention_days() -> u32 {
    DEFAULT_RETENTION_DAYS
}

impl Default for HistoryRetentionConfig {
    fn default() -> Self {
        Self {
            retention_days: DEFAULT_RETENTION_DAYS,
        }
    }
}

impl HistoryRetentionConfig {
    pub fn is_enabled(&self) -> bool {
        self.retention_days != KEEP_FOREVER
    }

    fn window(&self) -> Option<Duration> {
        self.is_enabled()
            .then(|| Duration::from_secs(u64::from(self.retention_days) * 24 * 60 * 60))
    }
}

pub fn load() -> HistoryRetentionConfig {
    match config_path() {
        Some(path) => load_from_path(&path),
        None => HistoryRetentionConfig::default(),
    }
}

pub fn load_from_path(path: &Path) -> HistoryRetentionConfig {
    let Ok(raw) = burin_tui_durable_file::read_to_string(path) else {
        return HistoryRetentionConfig::default();
    };
    serde_json::from_str::<Value>(&raw)
        .ok()
        .and_then(|doc| doc.get(TUI_KEY)?.get(HISTORY_KEY).cloned())
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

pub fn update(
    mutate: impl FnOnce(&mut HistoryRetentionConfig),
) -> Result<HistoryRetentionConfig, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut HistoryRetentionConfig),
) -> Result<HistoryRetentionConfig, ConfigFileError> {
    config_file::update_subtree(path, &[TUI_KEY, HISTORY_KEY], mutate)
}

/// Why the receipt looks the way it does. Three of these are distinct on
/// purpose: `NothingToDo` proves the sweep ran and measured, `Disabled`
/// proves it was told not to, and only `Swept` claims removal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RetentionOutcome {
    Swept,
    NothingToDo,
    Disabled,
    Cleared,
    Blocked,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionStoreCounts {
    pub soft_deleted: usize,
    pub hard_deleted: usize,
    /// Explicitly selected current conversation preserved by a project clear.
    #[serde(default)]
    pub open_preserved: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RetentionReceipt {
    pub schema_version: u32,
    pub outcome: RetentionOutcome,
    pub project_root: String,
    /// RFC 3339, UTC.
    pub recorded_at: String,
    pub retention_days: u32,
    /// RFC 3339 cutoff the sweep applied; absent when disabled or clearing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cutoff: Option<String>,
    pub session_store: SessionStoreCounts,
    pub tool_results_removed: usize,
    pub tool_diffs_removed: usize,
    /// Native Markdown conversation logs older than the same cutoff.
    #[serde(default)]
    pub conversation_logs_removed: usize,
    /// The prompt history carries no timestamps, so it is only ever cleared.
    pub input_history_cleared: bool,
    /// Content-addressed native attachment copies carry no independent age
    /// contract, so they are removed only by an explicit project clear.
    #[serde(default)]
    pub chat_assets_cleared: bool,
    /// Removed outright by `clear`, relative to the project root.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub removed_paths: Vec<String>,
    /// Anything that could not be removed. A receipt with errors still
    /// reports what did succeed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub errors: Vec<String>,
}

impl RetentionReceipt {
    fn new(
        outcome: RetentionOutcome,
        project_root: &str,
        retention_days: u32,
        now: SystemTime,
    ) -> Self {
        Self {
            schema_version: 1,
            outcome,
            project_root: project_root.to_string(),
            recorded_at: rfc3339(now),
            retention_days,
            cutoff: None,
            session_store: SessionStoreCounts::default(),
            tool_results_removed: 0,
            tool_diffs_removed: 0,
            conversation_logs_removed: 0,
            input_history_cleared: false,
            chat_assets_cleared: false,
            removed_paths: Vec::new(),
            errors: Vec::new(),
        }
    }

    pub fn removed_anything(&self) -> bool {
        self.session_store.hard_deleted > 0
            || self.session_store.soft_deleted > 0
            || self.tool_results_removed > 0
            || self.tool_diffs_removed > 0
            || self.conversation_logs_removed > 0
            || !self.removed_paths.is_empty()
    }

    /// One line for a status bar or a CLI, no protocol words.
    pub fn summary(&self) -> String {
        match self.outcome {
            RetentionOutcome::Disabled => crate::localization::translate("history retention is off (retentionDays = 0)").to_string(),
            RetentionOutcome::NothingToDo => localized_format!("history retention: nothing older than {} days to remove",
                self.retention_days),
            RetentionOutcome::Swept => localized_format!("history retention: removed {} session(s), {} tool result file(s), {} diff file(s), and {} conversation log(s) older than {} days",
                self.session_store.hard_deleted + self.session_store.soft_deleted,
                self.tool_results_removed,
                self.tool_diffs_removed,
                self.conversation_logs_removed,
                self.retention_days),
            RetentionOutcome::Cleared => localized_format!("local history cleared: removed {} session(s) and {} spooled path(s)",
                self.session_store.hard_deleted,
                self.removed_paths.len()),
            RetentionOutcome::Blocked => crate::localization::translate("history cleanup could not start; project history was left unchanged").to_string(),
        }
    }
}

/// Parse a user-typed window: a day count, or `forever`/`off`/`never` for
/// [`KEEP_FOREVER`]. Shared by the TUI command and the headless subcommand so
/// both accept the same words.
pub fn parse_retention_days(raw: &str) -> Result<u32, String> {
    const MAX_DAYS: u32 = 3650;
    let word = raw.trim().to_ascii_lowercase();
    if matches!(word.as_str(), "forever" | "off" | "never" | "0") {
        return Ok(KEEP_FOREVER);
    }
    match word.parse::<u32>() {
        Ok(days) if (1..=MAX_DAYS).contains(&days) => Ok(days),
        _ => Err(format!(
            "retention must be a number of days from 1 to {MAX_DAYS}, or `forever`; got {raw:?}"
        )),
    }
}

/// Plain-language status: the window in force and what the last sweep or
/// clear did, if one has run for this project.
pub fn describe_status(project_root: &str, config: &HistoryRetentionConfig) -> String {
    let window = if config.is_enabled() {
        localized_format!("Local session history for this project is kept for {} days, then removed at the next session start.",
            config.retention_days)
    } else {
        "Local session history for this project is kept forever (retentionDays = 0).".to_string()
    };
    match read_receipt(project_root) {
        Some(receipt) => localized_format!(
            "{window} Last run {}: {}.",
            receipt.recorded_at,
            receipt.summary(),
            window = window
        ),
        None => localized_format!("{window} No sweep has run here yet.", window = window),
    }
}

pub fn receipt_path(project_root: &str) -> PathBuf {
    Path::new(project_root).join(RECEIPT_RELATIVE_PATH)
}

pub fn read_receipt(project_root: &str) -> Option<RetentionReceipt> {
    let raw = burin_tui_durable_file::read_to_string(receipt_path(project_root)).ok()?;
    serde_json::from_str(&raw).ok()
}

/// Apply the configured window to one project. Never fails the caller: a
/// sweep that hits an error records it in the receipt and returns.
pub fn sweep_project(
    project_root: &str,
    config: &HistoryRetentionConfig,
    now: SystemTime,
) -> RetentionReceipt {
    let Some(window) = config.window() else {
        let mut receipt = RetentionReceipt::new(
            RetentionOutcome::Disabled,
            project_root,
            config.retention_days,
            now,
        );
        record_receipt(project_root, &mut receipt);
        return receipt;
    };
    let cutoff = now.checked_sub(window).unwrap_or(UNIX_EPOCH);
    let mut receipt = RetentionReceipt::new(
        RetentionOutcome::NothingToDo,
        project_root,
        config.retention_days,
        now,
    );
    receipt.cutoff = Some(rfc3339(cutoff));
    // The maintenance lease is exclusive, so hold it only for the store work.
    // The artifact sweep below touches the filesystem, not the session store,
    // and keeping the lease across it would block every ordinary reader of
    // this project for the whole pass.
    {
        let store = match open_canonical_store_for_maintenance(canonical_session_store_path(
            project_root,
        )) {
            Ok(store) => store,
            Err(error) => {
                receipt.outcome = RetentionOutcome::Blocked;
                receipt.errors.push(format!("history maintenance: {error}"));
                record_receipt(project_root, &mut receipt);
                return receipt;
            }
        };
        match sweep_session_store(&store, window, now) {
            Ok(counts) => receipt.session_store = counts,
            Err(error) => receipt.errors.push(format!("session store: {error}")),
        }
    }
    for artifact in AGE_SCOPED_ARTIFACTS {
        let directory = artifact.directory();
        match remove_files_older_than(
            &Path::new(project_root).join(".burin").join(directory),
            cutoff,
        ) {
            Ok(removed) => artifact.record_removed(&mut receipt, removed),
            Err(error) => receipt.errors.push(format!(".burin/{directory}: {error}")),
        }
    }
    if receipt.removed_anything() {
        receipt.outcome = RetentionOutcome::Swept;
    }
    record_receipt(project_root, &mut receipt);
    receipt
}

/// Remove the project's whole local history. Returns what was removed; a
/// path that did not exist is not an error and not listed.
///
/// Sessions go through the store's own `hard_delete` rather than by unlinking
/// the database: the interactive TUI runs this while its Harn engine still
/// holds the file open, and a row-level delete is the only form SQLite makes
/// safe under that connection.
///
/// `keep_session` names the session a live engine is still appending to; it
/// is left in place so the running conversation keeps persisting.
pub fn clear_project(
    project_root: &str,
    keep_session: Option<&str>,
    now: SystemTime,
) -> RetentionReceipt {
    let mut receipt =
        RetentionReceipt::new(RetentionOutcome::Cleared, project_root, KEEP_FOREVER, now);
    // Same reason as the sweep: the exclusive lease covers the session-store
    // deletion only, not the artifact removal that follows it.
    {
        let store = match open_canonical_store_for_maintenance(canonical_session_store_path(
            project_root,
        )) {
            Ok(store) => store,
            Err(error) => {
                receipt.outcome = RetentionOutcome::Blocked;
                receipt.errors.push(format!("history maintenance: {error}"));
                record_receipt(project_root, &mut receipt);
                return receipt;
            }
        };
        match delete_inactive_sessions(&store, keep_session) {
            Ok(counts) => receipt.session_store = counts,
            Err(error) => receipt.errors.push(format!("session store: {error}")),
        }
    }
    let root = Path::new(project_root);
    let mut targets: Vec<PathBuf> = AGE_SCOPED_ARTIFACTS
        .iter()
        .map(|artifact| root.join(".burin").join(artifact.directory()))
        .collect();
    let chat_assets = root.join(".burin").join("chat-assets");
    targets.push(chat_assets.clone());
    let input_history = root.join(".burin").join("input-history.ndjson");
    targets.push(input_history.clone());

    for target in targets {
        match remove_path(&target) {
            Ok(true) => {
                if target == input_history {
                    receipt.input_history_cleared = true;
                }
                if target == chat_assets {
                    receipt.chat_assets_cleared = true;
                }
                receipt.removed_paths.push(relative_display(root, &target));
            }
            Ok(false) => {}
            Err(error) => receipt
                .errors
                .push(format!("{}: {error}", relative_display(root, &target))),
        }
    }
    record_receipt(project_root, &mut receipt);
    receipt
}

fn delete_inactive_sessions(
    store: &SqliteSessionStore,
    keep_session: Option<&str>,
) -> Result<SessionStoreCounts, String> {
    let mut counts = SessionStoreCounts::default();
    // Open, closed, and soft-deleted rows all count as history; `list` with no
    // status filter returns every one that is not already hard-deleted.
    let sessions =
        block_on(store.list(ListFilter::default())).map_err(|error| error.to_string())?;
    for meta in sessions {
        if keep_session.is_some_and(|live| live == meta.id.as_str()) {
            counts.open_preserved += 1;
            continue;
        }
        block_on(store.hard_delete(&meta.id)).map_err(|error| format!("{}: {error}", meta.id))?;
        counts.hard_deleted += 1;
    }
    Ok(counts)
}

fn sweep_session_store(
    store: &SqliteSessionStore,
    window: Duration,
    now: SystemTime,
) -> Result<SessionStoreCounts, String> {
    // The caller opens the store for maintenance, which takes the exclusive
    // lease and excludes live writers. Persisted Open status means resumable
    // history, so it follows the same age policy.
    //
    // Harn's sweep is two-phase: a session past `max_age` is soft-deleted, and
    // a soft-deleted session past `grace` is hard-deleted on a later pass. The
    // window already is the operator's grace, so run both phases now rather
    // than leaving tombstones for the next start to find.
    let policy = RetentionPolicy {
        max_age_seconds: Some(window.as_secs()),
        min_age_before_archive_seconds: None,
        grace_seconds: 0,
    };
    let now_ms = epoch_ms(now);
    let first =
        block_on(store.sweep_retention(&policy, now_ms)).map_err(|error| error.to_string())?;
    let second =
        block_on(store.sweep_retention(&policy, now_ms)).map_err(|error| error.to_string())?;
    Ok(SessionStoreCounts {
        soft_deleted: first.soft_deleted + second.soft_deleted,
        hard_deleted: first.hard_deleted + second.hard_deleted,
        open_preserved: 0,
    })
}

fn remove_files_older_than(dir: &Path, cutoff: SystemTime) -> io::Result<usize> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error),
    };
    let mut removed = 0;
    for entry in entries {
        let entry = entry?;
        let metadata = entry.metadata()?;
        if !metadata.is_file() {
            continue;
        }
        let modified = metadata.modified()?;
        if modified < cutoff {
            fs::remove_file(entry.path())?;
            removed += 1;
        }
    }
    Ok(removed)
}

/// `Ok(true)` when something was removed, `Ok(false)` when there was nothing.
fn remove_path(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path).map(|_| true),
        Ok(_) => fs::remove_file(path).map(|_| true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

fn record_receipt(project_root: &str, receipt: &mut RetentionReceipt) {
    if let Err(error) = write_receipt(project_root, receipt) {
        receipt.errors.push(format!("receipt: {error}"));
    }
}

fn write_receipt(project_root: &str, receipt: &RetentionReceipt) -> io::Result<()> {
    let dir = ensure_project_burin_dir(project_root)?;
    let path = dir.join(
        Path::new(RECEIPT_RELATIVE_PATH)
            .file_name()
            .expect("receipt path has a file name"),
    );
    let bytes = serde_json::to_vec_pretty(receipt).map_err(io::Error::other)?;
    write_private_atomic(&path, &bytes)
}

fn relative_display(root: &Path, path: &Path) -> String {
    path.strip_prefix(root)
        .unwrap_or(path)
        .to_string_lossy()
        .into_owned()
}

fn epoch_ms(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn rfc3339(time: SystemTime) -> String {
    time::OffsetDateTime::from(time)
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_else(|_| epoch_ms(time).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session_catalog::open_canonical_store;
    use harn_session_store::{AppendEvent, SessionEventKind};

    fn tempdir() -> crate::test_dir::TestDir {
        crate::test_dir::TestDir::new("burin-history-retention-")
    }

    fn days(n: u64) -> Duration {
        Duration::from_secs(n * 24 * 60 * 60)
    }

    fn touch_with_age(path: &Path, now: SystemTime, age: Duration) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, b"spooled").unwrap();
        let file = fs::File::open(path).unwrap();
        file.set_modified(now - age).unwrap();
    }

    /// The store stamps `created_at_ms` itself, so a test ages a session by
    /// moving the sweep's clock forward rather than by backdating the row.
    fn seed_session(project_root: &str) -> String {
        let database = canonical_session_store_path(project_root);
        fs::create_dir_all(database.parent().unwrap()).unwrap();
        let store = open_canonical_store(&database).unwrap();
        let meta = block_on(store.create(harn_session_store::CreateSession::default())).unwrap();
        block_on(store.append(
            &meta.id,
            AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({"text": "hello"}),
            ),
        ))
        .unwrap();
        meta.id
    }

    fn seed_closed_session(project_root: &str) -> String {
        let id = seed_session(project_root);
        let store = open_canonical_store(canonical_session_store_path(project_root)).unwrap();
        block_on(store.close(&id)).unwrap();
        id
    }

    fn session_exists(project_root: &str, id: &str) -> bool {
        let store = open_canonical_store(canonical_session_store_path(project_root)).unwrap();
        block_on(store.describe(id)).is_ok()
    }

    #[test]
    fn the_default_window_is_finite_and_zero_means_keep_forever() {
        let config = HistoryRetentionConfig::default();
        assert!(config.is_enabled());
        assert_eq!(config.retention_days, DEFAULT_RETENTION_DAYS);
        let off = HistoryRetentionConfig { retention_days: 0 };
        assert!(!off.is_enabled());
        assert_eq!(off.window(), None);
    }

    #[test]
    fn config_reads_the_nested_camel_case_key_and_defaults_when_absent() {
        let dir = tempdir();
        let path = dir.join("config.json");
        fs::write(
            &path,
            r#"{"tui":{"history":{"retentionDays":7},"session":{}}}"#,
        )
        .unwrap();
        assert_eq!(load_from_path(&path).retention_days, 7);
        fs::write(&path, r#"{"tui":{"session":{}}}"#).unwrap();
        assert_eq!(load_from_path(&path), HistoryRetentionConfig::default());
        assert_eq!(
            load_from_path(&dir.join("missing.json")),
            HistoryRetentionConfig::default()
        );
    }

    #[test]
    fn update_persists_only_its_own_subtree() {
        let dir = tempdir();
        let path = dir.join("config.json");
        fs::write(&path, r#"{"tui":{"session":{"language":"fr"}},"other":1}"#).unwrap();
        update_at_path(&path, |config| config.retention_days = 3).unwrap();
        let doc: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(doc["tui"]["history"]["retentionDays"], 3);
        assert_eq!(doc["tui"]["session"]["language"], "fr");
        assert_eq!(doc["other"], 1);
    }

    #[test]
    fn a_disabled_window_writes_a_disabled_receipt_and_removes_nothing() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        touch_with_age(&dir.join(".burin/tool-results/old.txt"), now, days(400));
        let receipt = sweep_project(&root, &HistoryRetentionConfig { retention_days: 0 }, now);
        assert_eq!(receipt.outcome, RetentionOutcome::Disabled, "{receipt:?}");
        assert!(dir.join(".burin/tool-results/old.txt").exists());
        assert_eq!(
            read_receipt(&root).unwrap().outcome,
            RetentionOutcome::Disabled
        );
    }

    #[test]
    fn a_sweep_with_nothing_old_says_so_rather_than_looking_like_a_pass() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        // The sweep runs two days after the session was written: inside the
        // window, so nothing qualifies.
        let now = SystemTime::now() + days(2);
        touch_with_age(&dir.join(".burin/tool-results/fresh.txt"), now, days(1));
        let session = seed_session(&root);
        let receipt = sweep_project(&root, &HistoryRetentionConfig::default(), now);
        assert_eq!(
            receipt.outcome,
            RetentionOutcome::NothingToDo,
            "{receipt:?}"
        );
        assert!(receipt.cutoff.is_some());
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert!(dir.join(".burin/tool-results/fresh.txt").exists());
        assert!(session_exists(&root, &session));
    }

    #[test]
    fn a_sweep_removes_only_what_is_older_than_the_window_and_names_it() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        // Forty-five days after the session was written.
        let now = SystemTime::now() + days(45);
        touch_with_age(&dir.join(".burin/tool-results/old.txt"), now, days(31));
        touch_with_age(&dir.join(".burin/tool-results/fresh.txt"), now, days(1));
        touch_with_age(&dir.join(".burin/tool-diffs/old.diff"), now, days(90));
        touch_with_age(&dir.join(".burin/logs/old.md"), now, days(31));
        touch_with_age(&dir.join(".burin/logs/fresh.md"), now, days(1));
        let old_session = seed_closed_session(&root);

        let receipt = sweep_project(&root, &HistoryRetentionConfig::default(), now);

        assert_eq!(receipt.outcome, RetentionOutcome::Swept, "{receipt:?}");
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert_eq!(receipt.tool_results_removed, 1);
        assert_eq!(receipt.tool_diffs_removed, 1);
        assert_eq!(receipt.conversation_logs_removed, 1);
        assert_eq!(receipt.session_store.soft_deleted, 1);
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(!dir.join(".burin/tool-results/old.txt").exists());
        assert!(dir.join(".burin/tool-results/fresh.txt").exists());
        assert!(!dir.join(".burin/logs/old.md").exists());
        assert!(dir.join(".burin/logs/fresh.md").exists());
        assert!(!session_exists(&root, &old_session), "old session survived");
        assert!(receipt.summary().starts_with("history retention: removed"));
        assert_eq!(read_receipt(&root).unwrap(), receipt);
    }

    #[test]
    fn clear_removes_the_whole_record_and_lists_what_went() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        touch_with_age(&dir.join(".burin/tool-results/a.txt"), now, days(0));
        touch_with_age(&dir.join(".burin/tool-diffs/a.diff"), now, days(0));
        touch_with_age(&dir.join(".burin/logs/a.md"), now, days(0));
        touch_with_age(&dir.join(".burin/chat-assets/a.png"), now, days(0));
        fs::write(dir.join(".burin/input-history.ndjson"), "\"hi\"\n").unwrap();
        let session = seed_closed_session(&root);

        let receipt = clear_project(&root, None, now);

        assert_eq!(receipt.outcome, RetentionOutcome::Cleared, "{receipt:?}");
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert!(receipt.input_history_cleared);
        assert!(receipt.chat_assets_cleared);
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(
            !session_exists(&root, &session),
            "session survived the clear"
        );
        // The database file stays: a live engine may hold it open.
        assert!(canonical_session_store_path(&root).exists());
        assert!(!dir.join(".burin/tool-results").exists());
        assert!(!dir.join(".burin/tool-diffs").exists());
        assert!(!dir.join(".burin/logs").exists());
        assert!(!dir.join(".burin/chat-assets").exists());
        assert!(!dir.join(".burin/input-history.ndjson").exists());
        assert_eq!(
            receipt.removed_paths.len(),
            5,
            "{:?}",
            receipt.removed_paths
        );
        // The receipt itself survives the clear so the user can see it ran.
        assert_eq!(
            read_receipt(&root).unwrap().outcome,
            RetentionOutcome::Cleared
        );
    }

    #[test]
    fn clear_keeps_the_session_a_live_engine_is_still_writing() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let old = seed_closed_session(&root);
        let live = seed_session(&root);

        let receipt = clear_project(&root, Some(&live), SystemTime::now());

        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert_eq!(receipt.session_store.open_preserved, 1);
        assert!(!session_exists(&root, &old));
        assert!(session_exists(&root, &live), "live session was deleted");
    }

    #[test]
    fn live_writer_blocks_cleanup_and_dormant_history_is_removed_after_release() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let live_store = open_canonical_store(canonical_session_store_path(&root)).unwrap();
        let live = block_on(live_store.create(harn_session_store::CreateSession::default()))
            .unwrap()
            .id;
        let lease = harn_session_store::SessionWriteLease::try_acquire(
            canonical_session_store_path(&root).parent().unwrap(),
            &live,
        )
        .unwrap();
        let spool = dir.join(".burin/tool-results/keep.txt");
        fs::create_dir_all(spool.parent().unwrap()).unwrap();
        fs::write(&spool, "live output").unwrap();

        let receipt = sweep_project(
            &root,
            &HistoryRetentionConfig::default(),
            SystemTime::now() + days(45),
        );

        assert_eq!(receipt.outcome, RetentionOutcome::Blocked, "{receipt:?}");
        assert!(!receipt.errors.is_empty());
        assert!(spool.exists());
        let clear = clear_project(&root, None, SystemTime::now());
        assert_eq!(clear.outcome, RetentionOutcome::Blocked, "{clear:?}");
        assert!(spool.exists());
        assert!(block_on(live_store.describe(&live)).is_ok());
        block_on(live_store.append(
            &live,
            AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({"text": "still live"}),
            ),
        ))
        .expect("the owning handle can still append after another handle sweeps");
        // "After release" means the live writer is gone, so release both halves
        // of it. The lease alone is not enough: the open handle keeps the
        // project's shared admission, which an exclusive maintenance sweep
        // must still wait behind.
        drop(lease);
        drop(live_store);
        let receipt = sweep_project(
            &root,
            &HistoryRetentionConfig::default(),
            SystemTime::now() + days(45),
        );
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(!session_exists(&root, &live));
        assert!(!spool.exists());
    }

    #[test]
    fn different_projects_have_independent_maintenance_leases() {
        let first_root = tempdir();
        let second_root = tempdir();
        let first_store = canonical_session_store_path(&first_root.to_string_lossy());
        let second_store = canonical_session_store_path(&second_root.to_string_lossy());
        assert_ne!(first_store, second_store);

        let first_maintenance = open_canonical_store_for_maintenance(&first_store)
            .expect("the first project takes its maintenance lease");
        let second_maintenance = open_canonical_store_for_maintenance(&second_store)
            .expect("a different project has an independent maintenance lease");

        drop(second_maintenance);
        drop(first_maintenance);
    }

    #[test]
    fn retention_words_parse_to_one_window() {
        assert_eq!(parse_retention_days("forever"), Ok(KEEP_FOREVER));
        assert_eq!(parse_retention_days("OFF"), Ok(KEEP_FOREVER));
        assert_eq!(parse_retention_days("0"), Ok(KEEP_FOREVER));
        assert_eq!(parse_retention_days(" 14 "), Ok(14));
        assert!(parse_retention_days("0.5").is_err());
        assert!(parse_retention_days("99999").is_err());
        assert!(parse_retention_days("soon").is_err());
    }

    #[test]
    fn status_names_the_window_and_the_last_receipt() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let config = HistoryRetentionConfig::default();
        let before = describe_status(&root, &config);
        assert!(before.contains("kept for 30 days"), "{before}");
        assert!(before.ends_with("No sweep has run here yet."), "{before}");

        sweep_project(&root, &config, SystemTime::now());
        let after = describe_status(&root, &config);
        assert!(after.contains("nothing older than 30 days"), "{after}");

        let off = describe_status(
            &root,
            &HistoryRetentionConfig {
                retention_days: KEEP_FOREVER,
            },
        );
        assert!(off.contains("kept forever"), "{off}");
    }

    #[test]
    fn clearing_an_empty_project_is_not_an_error() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let receipt = clear_project(&root, None, SystemTime::now());
        assert_eq!(receipt.outcome, RetentionOutcome::Cleared, "{receipt:?}");
        assert!(receipt.removed_paths.is_empty());
        assert!(receipt.errors.is_empty());
    }

    #[test]
    fn a_receipt_that_cannot_be_persisted_is_not_reported_as_success() {
        let dir = tempdir();
        fs::write(dir.join(".burin"), "not a directory").unwrap();
        let root = dir.to_string_lossy().into_owned();

        let receipt = sweep_project(&root, &HistoryRetentionConfig::default(), SystemTime::now());

        assert!(!receipt.errors.is_empty(), "{receipt:?}");
        assert!(read_receipt(&root).is_none());
    }
}
