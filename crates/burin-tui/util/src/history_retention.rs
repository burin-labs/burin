//! Local session-history retention (bc#7576).
//!
//! A project's local record holds the full text of every tool call and every
//! tool result: `.harn/session-store.sqlite`, the spooled tool output under
//! `.burin/tool-results/`, the edit diffs under `.burin/tool-diffs/`, and the
//! prompt history in `.burin/input-history.ndjson`. Credentials are redacted
//! before any of it is written and the directories are owner-only, but until
//! this module nothing ever removed any of it.
//!
//! Two operations, one owner:
//!
//! - [`sweep_project`] runs at session start. It removes the chats a person
//!   deleted, whatever the window, then the chats last used before the cutoff and
//!   the spooled files last written before it. Its receipt names what went. A
//!   sweep that found nothing and a sweep that was disabled are different
//!   receipts, so an inert setting cannot pass for a tuned one.
//! - [`clear_project`] is "forget what you saw": it removes the local record
//!   Burin wrote for the project and writes the same receipt shape with
//!   `outcome: cleared`.
//!
//! The window lives at `tui.history.retentionDays` in `~/.burin/config.json`.
//! The Swift IDE applies its typed delta onto the raw document, so an added
//! nested key survives a round trip through the other writer.

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use futures::executor::block_on;
use harn_session_store::{
    ListFilter, SessionMeta, SessionStatus, SessionStore, SqliteSessionStore,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::burin_dir::{ensure_project_burin_dir, linked_folder};
use crate::config_file::{self, ConfigFileError};
use crate::open_chats::{self, Deletion, OpenIn};
use crate::private_state::write_private_atomic;
use crate::session_catalog::{canonical_session_store_path, open_canonical_store_for_maintenance};
use crate::session_config::config_path;
use crate::sha256::sha256_hex;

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
enum SpooledArtifact {
    ToolResults,
    ToolDiffs,
    ConversationLogs,
    /// Pasted images, which an earlier Mac version kept here. Cleared on
    /// request, never by age: a saved conversation may still show one.
    ChatAssets,
    /// Pasted text opened in a pager.
    ComposerPastes,
    /// Edits that were refused, with the text they would have written.
    RejectedEdits,
    /// Conversations an earlier Mac version saved as files.
    ChatHistory,
    /// Notes typed with `/feedback`, and conversations of earlier versions.
    Conversations,
}

const AGE_SCOPED_ARTIFACTS: [SpooledArtifact; 3] = [
    SpooledArtifact::ToolResults,
    SpooledArtifact::ToolDiffs,
    SpooledArtifact::ConversationLogs,
];

/// What an explicit clear removes besides the sessions and prompt history.
const CLEARED_ARTIFACTS: [SpooledArtifact; 8] = [
    SpooledArtifact::ToolResults,
    SpooledArtifact::ToolDiffs,
    SpooledArtifact::ConversationLogs,
    SpooledArtifact::ChatAssets,
    SpooledArtifact::ComposerPastes,
    SpooledArtifact::RejectedEdits,
    SpooledArtifact::ChatHistory,
    SpooledArtifact::Conversations,
];

/// What a clear removes besides the sessions, for the question people confirm.
pub fn cleared_with_sessions() -> &'static str {
    crate::localization::translate("tool results, diffs, conversation logs, pasted text and images, refused edits, notes typed with /feedback, and prompt history")
}

/// What a clear does with chats other windows show. The Mac app does not say yet
/// which chats it has open.
pub fn clear_reaches_open_conversations(project_root: &str) -> &'static str {
    crate::localization::translate(if open_chats::can_protect(project_root) {
        "A conversation open in another terminal window stays; one open in the Mac app goes too."
    } else {
        "A conversation open in another window or in the Mac app goes too."
    })
}

/// What a clear leaves, so that nobody expects it to take back changes.
pub fn clear_keeps_checkpoints() -> &'static str {
    crate::localization::translate("Checkpoints stay, so files can still be restored.")
}

impl SpooledArtifact {
    const fn directory(self) -> &'static str {
        match self {
            Self::ToolResults => "tool-results",
            Self::ToolDiffs => "tool-diffs",
            Self::ConversationLogs => "logs",
            Self::ChatAssets => "chat-assets",
            Self::ComposerPastes => "composer-pastes",
            Self::RejectedEdits => "rejected-edits",
            Self::ChatHistory => "chat-history",
            Self::Conversations => "conversations",
        }
    }

    const fn conversation_suffixes(self) -> &'static [&'static str] {
        match self {
            Self::ChatHistory => &[".json"],
            Self::Conversations => &[
                ".json",
                ".ndjson",
                ".feedback.jsonl",
                ".feedback.jsonl.lock",
            ],
            _ => &[],
        }
    }

    /// The conversation a file in this folder belongs to, if its name says so.
    fn conversation(self, name: &str) -> Option<&str> {
        self.conversation_suffixes()
            .iter()
            .find_map(|suffix| name.strip_suffix(suffix))
    }

    /// The names of the files one chat has in this folder.
    fn files_of(self, id: &str) -> Vec<String> {
        // An imported id is not always one of Harn's, and must not lead elsewhere.
        if Path::new(id).file_name() != Some(id.as_ref()) {
            return Vec::new();
        }
        if matches!(self, Self::ConversationLogs) {
            let is_uuid = is_uuid(id, |c| c.is_ascii_hexdigit());
            return vec![if is_uuid {
                format!("{}.md", id.to_ascii_lowercase())
            } else {
                format!("{}.md", sha256_hex(id.as_bytes()))
            }];
        }
        let suffixes = self.conversation_suffixes().iter();
        suffixes.map(|suffix| format!("{id}{suffix}")).collect()
    }

    /// Whether Burin gives a file in this folder such a name. Anything else
    /// there was put there by a person or another program.
    fn is_burin_file(self, name: &str) -> bool {
        let is_word = |text: &str| {
            !text.is_empty()
                && text
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
        };
        let is_hex = |c: char| matches!(c, '0'..='9' | 'a'..='f');
        let is_sha256 = |text: &str| text.len() == 64 && text.chars().all(is_hex);
        let is_number = |text: &str| !text.is_empty() && text.chars().all(|c| c.is_ascii_digit());
        match self {
            Self::ToolResults => name.strip_suffix(".txt").is_some_and(is_word),
            Self::ToolDiffs => name
                .strip_suffix(".diff")
                .and_then(|stem| stem.strip_prefix("diff"))
                .is_some_and(|rest| rest.is_empty() || (rest.starts_with('-') && is_word(rest))),
            // The conversation's UUID, or the SHA-256 of another kind of id.
            Self::ConversationLogs => name
                .strip_suffix(".md")
                .is_some_and(|stem| is_uuid(stem, is_hex) || is_sha256(stem)),
            Self::ChatAssets => name.strip_suffix(".png").is_some_and(is_sha256),
            Self::ComposerPastes => name
                .strip_suffix(".txt")
                .and_then(|stem| stem.strip_prefix("paste-pb-"))
                .is_some_and(|rest| match rest.split_once('-') {
                    Some((paste, copy)) => is_number(paste) && is_number(copy),
                    None => is_number(rest),
                }),
            Self::RejectedEdits => name
                .strip_suffix(".rejected.json")
                .and_then(|stem| stem.split_once('-'))
                .is_some_and(|(index, file)| {
                    index.len() >= 3 && is_number(index) && !file.is_empty()
                }),
            Self::ChatHistory => self
                .conversation(name)
                .is_some_and(|id| is_uuid(id, |c| matches!(c, '0'..='9' | 'A'..='F'))),
            // An id of another shape counts only when the sessions name it.
            Self::Conversations => self
                .conversation(name)
                .is_some_and(|id| is_uuid(id, |c| c.is_ascii_hexdigit())),
        }
    }

    fn record_removed(self, receipt: &mut RetentionReceipt, removed: usize) {
        match self {
            Self::ToolResults => receipt.tool_results_removed += removed,
            Self::ToolDiffs => receipt.tool_diffs_removed += removed,
            Self::ConversationLogs => receipt.conversation_logs_removed += removed,
            Self::ChatAssets => receipt.chat_assets_cleared = removed > 0,
            Self::ComposerPastes
            | Self::RejectedEdits
            | Self::ChatHistory
            | Self::Conversations => {}
        }
    }
}

fn is_uuid(text: &str, is_hex: impl Fn(char) -> bool) -> bool {
    text.len() == 36
        && text.char_indices().all(|(index, c)| match index {
            8 | 13 | 18 | 23 => c == '-',
            _ => is_hex(c),
        })
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryRetentionConfig {
    /// Sessions not used for this long, and spooled tool output written before
    /// then, are removed at the next session start. `0` keeps everything.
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
    /// Open conversations preserved by a project clear.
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
    /// What stayed although it lies where history is kept, and why.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub kept: Vec<String>,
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
            kept: Vec::new(),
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
        let summary = self.outcome_summary();
        if self.kept.is_empty() {
            return summary;
        }
        localized_format!(
            "{summary}. Not removed: {}",
            self.kept.join(". "),
            summary = summary
        )
    }

    fn outcome_summary(&self) -> String {
        match self.outcome {
            RetentionOutcome::Disabled => crate::localization::translate("history retention is off (retentionDays = 0)").to_string(),
            RetentionOutcome::NothingToDo => localized_format!("history retention: nothing unused for {} days to remove",
                self.retention_days),
            RetentionOutcome::Swept => localized_format!("history retention: removed {} session(s), {} tool result file(s), {} diff file(s), and {} conversation log(s) not used for {} days",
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
        localized_format!("Chats in this project are kept for {} days after their last use, then removed at the next session start.",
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
    sweep_project_keeping(project_root, config, now, &[])
}

/// [`sweep_project`], but the chats in `keep` stay however old they are: someone
/// has them open.
pub fn sweep_project_keeping(
    project_root: &str,
    config: &HistoryRetentionConfig,
    now: SystemTime,
    keep: &[String],
) -> RetentionReceipt {
    let window = config.window();
    let cutoff = window.map(|window| now.checked_sub(window).unwrap_or(UNIX_EPOCH));
    let mut receipt = RetentionReceipt::new(
        match window {
            Some(_) => RetentionOutcome::NothingToDo,
            None => RetentionOutcome::Disabled,
        },
        project_root,
        config.retention_days,
        now,
    );
    receipt.cutoff = cutoff.map(rfc3339);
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
        let swept = sweep_session_store(project_root, &store, window, now, keep, &mut receipt);
        if let Err(error) = swept {
            receipt.errors.push(format!("session store: {error}"));
        }
    }
    let Some(cutoff) = cutoff else {
        record_receipt(project_root, &mut receipt);
        return receipt;
    };
    for artifact in AGE_SCOPED_ARTIFACTS {
        let directory = artifact.directory();
        if let Some(link) = linked_folder(project_root, directory) {
            note_link(&mut receipt, &link);
            continue;
        }
        let goes = |name: &str, modified: SystemTime| {
            if !artifact.is_burin_file(name) {
                Fate::NotBurins
            } else if modified < cutoff {
                Fate::Goes
            } else {
                Fate::Stays
            }
        };
        match remove_burin_files(project_root, artifact, goes) {
            Ok(done) => artifact.record_removed(&mut receipt, done.removed),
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
/// is left in place so the running conversation keeps persisting, and so are
/// the conversations other windows have open. Their files
/// stay too: those that carry its id, and of the others everything changed
/// since the first of them began, because their names do not say whose they are.
pub fn clear_project(
    project_root: &str,
    keep_session: Option<&str>,
    now: SystemTime,
) -> RetentionReceipt {
    let mut receipt =
        RetentionReceipt::new(RetentionOutcome::Cleared, project_root, KEEP_FOREVER, now);
    // Same reason as the sweep: the exclusive lease covers the session-store
    // deletion only, not the artifact removal that follows it.
    let sessions = {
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
        delete_inactive_sessions(project_root, &store, keep_session, &mut receipt)
    };
    if !receipt.errors.is_empty() {
        // The chats are still there, and so are their files: try again.
        if sessions.deleted.is_empty() {
            receipt.outcome = RetentionOutcome::Blocked;
        }
        record_receipt(project_root, &mut receipt);
        return receipt;
    }
    let mut kept = sessions.kept;
    // Whoever clears history must not believe everything is gone when it is not.
    if sessions.open_in_terminal > 0 {
        receipt.kept.push(localized_format!(
            "{} conversation(s) open in a terminal window. To remove them, close them and clear the history again",
            sessions.open_in_terminal
        ));
    }
    if sessions.open_in_mac_app > 0 {
        receipt.kept.push(localized_format!(
            "{} conversation(s) open in the Mac app. To remove them, close them and clear the history again",
            sessions.open_in_mac_app
        ));
    }
    if let Some(id) = keep_session.filter(|id| kept.iter().all(|(kept, _)| kept != id)) {
        // The store does not know it, so it may have begun at any time.
        kept.push((id.to_string(), UNIX_EPOCH));
    }
    let kept_since = kept.iter().map(|(_, began)| *began).min();
    for artifact in CLEARED_ARTIFACTS {
        if let Some(link) = linked_folder(project_root, artifact.directory()) {
            note_link(&mut receipt, &link);
            continue;
        }
        let relative = format!(".burin/{}", artifact.directory());
        let directory = Path::new(project_root).join(&relative);
        let goes = |name: &str, modified: SystemTime| {
            if let Some(id) = artifact.conversation(name) {
                let is_kept = kept.iter().any(|(kept, _)| kept.eq_ignore_ascii_case(id));
                return if is_kept {
                    Fate::Stays
                } else if artifact.is_burin_file(name) || sessions.deleted.iter().any(|d| d == id) {
                    Fate::Goes
                } else {
                    Fate::NotBurins
                };
            }
            if !artifact.is_burin_file(name) {
                Fate::NotBurins
            } else if kept_since.is_some_and(|since| modified >= since) {
                Fate::Stays
            } else {
                Fate::Goes
            }
        };
        let done = match remove_burin_files(project_root, artifact, goes) {
            Ok(done) => done,
            Err(error) => {
                receipt.errors.push(format!("{relative}: {error}"));
                continue;
            }
        };
        if done.removed > 0 {
            artifact.record_removed(&mut receipt, done.removed);
            if !receipt.removed_paths.contains(&relative) {
                receipt.removed_paths.push(relative);
            }
        }
        if done.stayed > 0 {
            receipt.kept.push(localized_format!(
                "{} has files the open conversation may still need",
                directory.display()
            ));
        }
        if done.not_burins > 0 {
            receipt.kept.push(match artifact {
                SpooledArtifact::Conversations => localized_format!(
                    "{} has files that match no saved conversation",
                    directory.display()
                ),
                _ => localized_format!("{} has files Burin did not write", directory.display()),
            });
        }
        // Only an empty folder goes, so an error here needs no mention.
        let _ = fs::remove_dir(&directory);
    }
    if let Some(link) = linked_folder(project_root, "") {
        note_link(&mut receipt, &link);
    } else {
        let input_history = ".burin/input-history.ndjson";
        match fs::remove_file(Path::new(project_root).join(input_history)) {
            Ok(()) => {
                receipt.input_history_cleared = true;
                receipt.removed_paths.push(input_history.to_string());
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => receipt.errors.push(format!("{input_history}: {error}")),
        }
    }
    record_receipt(project_root, &mut receipt);
    receipt
}

#[derive(Default)]
struct ClearedSessions {
    deleted: Vec<String>,
    /// The open conversations, with the time each began.
    kept: Vec<(String, SystemTime)>,
    open_in_terminal: usize,
    open_in_mac_app: usize,
}

fn delete_inactive_sessions(
    project_root: &str,
    store: &SqliteSessionStore,
    keep_session: Option<&str>,
    receipt: &mut RetentionReceipt,
) -> ClearedSessions {
    let mut cleared = ClearedSessions::default();
    // Open, closed, and soft-deleted sessions all count as history.
    let sessions = match list_all_sessions(store) {
        Ok(sessions) => sessions,
        Err(error) => {
            receipt.errors.push(format!("session store: {error}"));
            return cleared;
        }
    };
    for meta in sessions {
        let alone = match keep_session {
            Some(live) if live == meta.id => None,
            _ => match Deletion::claim(project_root, [meta.id.as_str()]) {
                Ok(alone) => Some(alone),
                Err(program) => {
                    match program {
                        OpenIn::Terminal => cleared.open_in_terminal += 1,
                        OpenIn::MacApp => cleared.open_in_mac_app += 1,
                    }
                    None
                }
            },
        };
        let Some(_alone) = alone else {
            receipt.session_store.open_preserved += 1;
            let began = Duration::from_millis(u64::try_from(meta.created_at_ms).unwrap_or(0));
            cleared.kept.push((meta.id, UNIX_EPOCH + began));
            continue;
        };
        if let Err(error) = delete_session(project_root, store, &meta.id, receipt) {
            receipt.errors.push(format!("session store: {error}"));
            break;
        }
        cleared.deleted.push(meta.id);
    }
    cleared
}

/// Delete the chats a person deleted, and with a `window` those nobody has used
/// within it, each in one transaction.
///
/// Age counts from a chat's last change: an old chat still in use stays. Harn's
/// `RetentionPolicy` counts from its creation, so it does not decide here.
///
/// The caller holds the exclusive maintenance lease, so nothing writes meanwhile.
/// A chat some window shows stays whole, however long ago it was last used.
fn sweep_session_store(
    project_root: &str,
    store: &SqliteSessionStore,
    window: Option<Duration>,
    now: SystemTime,
    keep: &[String],
    receipt: &mut RetentionReceipt,
) -> Result<(), String> {
    let now_ms = epoch_ms(now);
    let sessions = list_all_sessions(store)?;
    for family in session_families(&sessions) {
        let (live, deleted): (Vec<_>, Vec<_>) = family
            .into_iter()
            .filter(|session| match session.status {
                SessionStatus::Open | SessionStatus::Closed => true,
                SessionStatus::SoftDeleted => session.soft_deleted_at_ms.is_some(),
                _ => false,
            })
            .partition(|session| session.status != SessionStatus::SoftDeleted);
        for session in deleted {
            if let Ok(_alone) = Deletion::claim(project_root, [session.id.as_str()]) {
                delete_session(project_root, store, &session.id, receipt)?;
            }
        }
        let Some(window) = window else { continue };
        if live.is_empty()
            || !live
                .iter()
                .all(|session| is_unused(session, window, now_ms) && !keep.contains(&session.id))
        {
            continue;
        }
        let ids = live.iter().map(|session| session.id.as_str());
        let Ok(_alone) = Deletion::claim(project_root, ids) else {
            continue;
        };
        for session in live {
            let current = block_on(store.describe(&session.id))
                .map_err(|error| format!("{}: {error}", session.id))?;
            if !is_unused(&current, window, now_ms) {
                break;
            }
            delete_session(project_root, store, &session.id, receipt)?;
        }
    }
    Ok(())
}

/// Whether `session` was last used at least `window` ago. A time that cannot be
/// right, unset or still to come, says nothing about its age.
fn is_unused(session: &SessionMeta, window: Duration, now_ms: i64) -> bool {
    let last_used = session.updated_at_ms;
    last_used > 0
        && u128::try_from(now_ms - last_used).is_ok_and(|unused| unused >= window.as_millis())
}

/// The sessions grouped with those they started or were forked from, so that a
/// chat never loses its parts.
fn session_families(sessions: &[SessionMeta]) -> Vec<Vec<&SessionMeta>> {
    let mut family_of: HashMap<&str, usize> = HashMap::new();
    let mut families: Vec<Vec<&SessionMeta>> = Vec::new();
    let mut relatives: HashMap<&str, Vec<&str>> = HashMap::new();
    for session in sessions {
        if let Some(parent) = session.parent_session_id.as_deref() {
            relatives.entry(&session.id).or_default().push(parent);
            relatives.entry(parent).or_default().push(&session.id);
        }
    }
    for session in sessions {
        let mut next = vec![session.id.as_str()];
        while let Some(id) = next.pop() {
            if family_of.contains_key(id) {
                continue;
            }
            family_of.insert(id, families.len());
            next.extend(relatives.get(id).into_iter().flatten());
        }
        let family = family_of[session.id.as_str()];
        if family == families.len() {
            families.push(Vec::new());
        }
        families[family].push(session);
    }
    families
}

/// Every session in the store, which hands them out in pages.
fn list_all_sessions(store: &SqliteSessionStore) -> Result<Vec<SessionMeta>, String> {
    let mut sessions: Vec<SessionMeta> = Vec::new();
    loop {
        let page = block_on(store.list(ListFilter {
            cursor: sessions.last().map(|session| session.id.clone()),
            ..ListFilter::default()
        }))
        .map_err(|error| error.to_string())?;
        if page.is_empty() {
            return Ok(sessions);
        }
        sessions.extend(page);
    }
}

fn delete_session(
    project_root: &str,
    store: &SqliteSessionStore,
    id: &str,
    receipt: &mut RetentionReceipt,
) -> Result<(), String> {
    for path in erase_chat(project_root, store, id)? {
        let artifact = if path.extension().is_some_and(|extension| extension == "md") {
            SpooledArtifact::ConversationLogs
        } else {
            SpooledArtifact::Conversations
        };
        artifact.record_removed(receipt, 1);
        let folder = format!(".burin/{}", artifact.directory());
        if receipt.outcome == RetentionOutcome::Cleared && !receipt.removed_paths.contains(&folder)
        {
            receipt.removed_paths.push(folder);
        }
    }
    receipt.session_store.hard_deleted += 1;
    Ok(())
}

/// Remove everything that belongs to one chat: its files, then its record.
/// Every way to delete a chat ends here. The caller holds its [`Deletion`].
///
/// The record goes last, so that a file that could not be removed is tried again.
/// Tool results and diffs do not say whose they are, so they go by age.
pub(crate) fn erase_chat(
    project_root: &str,
    store: &SqliteSessionStore,
    id: &str,
) -> Result<Vec<PathBuf>, String> {
    let mut removed = Vec::new();
    for artifact in [
        SpooledArtifact::Conversations,
        SpooledArtifact::ConversationLogs,
    ] {
        if linked_folder(project_root, artifact.directory()).is_some() {
            continue;
        }
        let folder = Path::new(project_root)
            .join(".burin")
            .join(artifact.directory());
        for name in artifact.files_of(id) {
            let path = folder.join(name);
            match fs::remove_file(&path) {
                Ok(()) => removed.push(path),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(format!("{}: {error}", path.display())),
            }
        }
    }
    block_on(store.hard_delete(id)).map_err(|error| format!("{id}: {error}"))?;
    Ok(removed)
}

/// Say once that what lies behind `link` was left alone.
fn note_link(receipt: &mut RetentionReceipt, link: &Path) {
    let note = localized_format!(
        "{} is a link; replace it with a real folder",
        link.display()
    );
    if !receipt.kept.contains(&note) {
        receipt.kept.push(note);
    }
}

enum Fate {
    Goes,
    Stays,
    NotBurins,
}

#[derive(Default)]
struct Cleanup {
    removed: usize,
    stayed: usize,
    not_burins: usize,
}

/// Remove the files in `artifact`'s folder that `fate` says go, by name and
/// time of the last change. The caller has made sure that no link leads to the
/// folder.
fn remove_burin_files(
    project_root: &str,
    artifact: SpooledArtifact,
    fate: impl Fn(&str, SystemTime) -> Fate,
) -> io::Result<Cleanup> {
    let directory = artifact.directory();
    let entries = match fs::read_dir(Path::new(project_root).join(".burin").join(directory)) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Cleanup::default()),
        Err(error) => return Err(error),
    };
    let mut done = Cleanup::default();
    for entry in entries {
        let entry = entry?;
        let metadata = entry.metadata()?;
        let fate = match entry.file_name().to_str() {
            Some(name) if metadata.is_file() => fate(name, metadata.modified()?),
            _ => Fate::NotBurins,
        };
        match fate {
            Fate::Goes => {
                fs::remove_file(entry.path())?;
                done.removed += 1;
            }
            Fate::Stays => done.stayed += 1,
            Fate::NotBurins => done.not_burins += 1,
        }
    }
    Ok(done)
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
    use crate::open_chats::OpenChat;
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

    /// The store stamps its times itself. A test ages a session by moving the
    /// sweep's clock forward, or with [`set_times`].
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

    /// Says when `id` began and was last used, in days before `now`.
    fn set_times(project_root: &str, id: &str, now: SystemTime, began: i64, used: i64) {
        const DAY_MS: i64 = 24 * 60 * 60 * 1000;
        let database = canonical_session_store_path(project_root);
        assert!(
            database.starts_with(std::env::temp_dir()),
            "only a made-up store may be changed: {}",
            database.display()
        );
        let now_ms = epoch_ms(now);
        let changed = rusqlite::Connection::open(database)
            .unwrap()
            .execute(
                "UPDATE sessions SET created_at_ms = ?1, updated_at_ms = ?2 WHERE id = ?3",
                rusqlite::params![now_ms - began * DAY_MS, now_ms - used * DAY_MS, id],
            )
            .unwrap();
        assert_eq!(changed, 1);
    }

    fn seed_sub_session(project_root: &str, parent: &str) -> String {
        let store = open_canonical_store(canonical_session_store_path(project_root)).unwrap();
        block_on(store.create(harn_session_store::CreateSession {
            parent_session_id: Some(parent.to_string()),
            ..Default::default()
        }))
        .unwrap()
        .id
    }

    fn sweep(project_root: &str, now: SystemTime) -> RetentionReceipt {
        let receipt = sweep_project(project_root, &HistoryRetentionConfig::default(), now);
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        receipt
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
        touch_with_age(&dir.join(".burin/tool-diffs/diff-old.diff"), now, days(90));
        touch_with_age(
            &dir.join(".burin/logs/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md"),
            now,
            days(31),
        );
        touch_with_age(
            &dir.join(".burin/logs/1d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md"),
            now,
            days(1),
        );
        let old_session = seed_closed_session(&root);

        let receipt = sweep_project(&root, &HistoryRetentionConfig::default(), now);

        assert_eq!(receipt.outcome, RetentionOutcome::Swept, "{receipt:?}");
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert_eq!(receipt.tool_results_removed, 1);
        assert_eq!(receipt.tool_diffs_removed, 1);
        assert_eq!(receipt.conversation_logs_removed, 1);
        assert_eq!(receipt.session_store.soft_deleted, 0);
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(!dir.join(".burin/tool-results/old.txt").exists());
        assert!(dir.join(".burin/tool-results/fresh.txt").exists());
        assert!(!dir
            .join(".burin/logs/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md")
            .exists());
        assert!(dir
            .join(".burin/logs/1d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md")
            .exists());
        assert!(!session_exists(&root, &old_session), "old session survived");
        assert!(receipt.summary().starts_with("history retention: removed"));
        assert_eq!(read_receipt(&root).unwrap(), receipt);
    }

    #[test]
    fn a_chat_goes_by_its_last_use_not_by_the_day_it_began() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        let in_use = seed_session(&root);
        set_times(&root, &in_use, now, 31, 1);
        let unused = seed_session(&root);
        set_times(&root, &unused, now, 60, 31);

        let receipt = sweep(&root, now);

        assert!(session_exists(&root, &in_use), "a chat in use was deleted");
        assert!(!session_exists(&root, &unused));
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(receipt.summary().contains("removed 1 session(s)"));
    }

    #[test]
    fn a_chat_and_the_sessions_it_started_stay_or_go_together() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        // The chat in use, an old part of it, and a part of that part.
        let chat = seed_session(&root);
        let part = seed_sub_session(&root, &chat);
        let inner = seed_sub_session(&root, &part);
        // An old chat of which only a part was used lately.
        let old_chat = seed_session(&root);
        let used_part = seed_sub_session(&root, &old_chat);
        // A chat nobody used, with its part.
        let unused = seed_session(&root);
        let unused_part = seed_sub_session(&root, &unused);
        for id in [&part, &inner, &old_chat, &unused, &unused_part] {
            set_times(&root, id, now, 60, 40);
        }
        for id in [&chat, &used_part] {
            set_times(&root, id, now, 60, 1);
        }

        sweep(&root, now);

        for id in [&chat, &part, &inner, &old_chat, &used_part] {
            assert!(session_exists(&root, id), "a chat in use lost a part");
        }
        for id in [&unused, &unused_part] {
            assert!(!session_exists(&root, id));
        }
    }

    #[test]
    fn a_time_that_cannot_be_right_keeps_the_chat() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        let unset = seed_session(&root);
        rusqlite::Connection::open(canonical_session_store_path(&root))
            .unwrap()
            .execute("UPDATE sessions SET updated_at_ms = 0", [])
            .unwrap();
        let to_come = seed_session(&root);
        set_times(&root, &to_come, now, 60, -60);

        sweep(&root, now);

        assert!(session_exists(&root, &unset));
        assert!(session_exists(&root, &to_come));
    }

    #[test]
    fn keeping_history_forever_removes_no_chat() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        let old = seed_session(&root);
        set_times(&root, &old, now, 4000, 4000);
        sweep_project(&root, &FOREVER, now);
        assert!(session_exists(&root, &old));
    }

    #[test]
    fn a_chat_someone_has_open_stays_with_its_parts_however_old_it_is() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        let open = seed_session(&root);
        let part = seed_sub_session(&root, &open);
        let other = seed_session(&root);
        for id in [&open, &part, &other] {
            set_times(&root, id, now, 60, 60);
        }
        let config = HistoryRetentionConfig::default();
        sweep_project_keeping(&root, &config, now, std::slice::from_ref(&open));
        assert!(session_exists(&root, &open));
        assert!(session_exists(&root, &part));
        assert!(!session_exists(&root, &other));
    }

    /// Only does something in the process the next test starts.
    #[test]
    fn sweep_in_a_process_of_its_own() {
        let Some(root) = std::env::var_os("BURIN_SWEEP_TEST_ROOT") else {
            return;
        };
        let root = root.into_string().unwrap();
        sweep_project(&root, &HistoryRetentionConfig::default(), SystemTime::now());
    }

    /// The Mac app ends the clean-up as soon as someone needs the store.
    #[test]
    fn a_clean_up_ended_halfway_leaves_every_other_chat_whole() {
        const CHATS: i64 = 400;
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        for _ in 0..CHATS {
            let id = seed_session(&root);
            set_times(&root, &id, now, 60, 60);
        }
        let database = canonical_session_store_path(&root);
        let count = |query: &str| -> i64 {
            let store = rusqlite::Connection::open_with_flags(
                &database,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            )
            .unwrap();
            store.busy_timeout(Duration::from_secs(5)).unwrap();
            store.query_row(query, [], |row| row.get(0)).unwrap()
        };
        let chats = || count("SELECT count(*) FROM sessions");
        assert_eq!(chats(), CHATS);

        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "history_retention::tests::sweep_in_a_process_of_its_own",
            ])
            .env("BURIN_SWEEP_TEST_ROOT", &root)
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        while chats() == CHATS {
            assert!(
                child.try_wait().unwrap().is_none(),
                "the clean-up never began"
            );
        }
        child.kill().unwrap();
        child.wait().unwrap();

        let left = chats();
        assert!(left > 0 && left < CHATS, "it was not ended halfway: {left}");
        let store = rusqlite::Connection::open(&database).unwrap();
        let state: String = store
            .query_row("PRAGMA integrity_check", [], |row| row.get(0))
            .unwrap();
        assert_eq!(state, "ok");
        drop(store);
        assert_eq!(
            count(
                "SELECT count(*) FROM sessions WHERE id NOT IN (SELECT session_id FROM session_events)"
            ),
            0,
            "a chat that stayed lost its messages"
        );
        assert_eq!(
            count(
                "SELECT count(*) FROM session_events WHERE session_id NOT IN (SELECT id FROM sessions)"
            ),
            0,
            "messages of a deleted chat were left behind"
        );
        sweep(&root, now);
        assert_eq!(chats(), 0, "the next clean-up did not finish the work");
    }

    #[test]
    fn a_chat_already_marked_as_deleted_goes_without_its_relatives() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let chat = seed_session(&root);
        let deleted = seed_sub_session(&root, &chat);
        mark_deleted(&root, &deleted);
        sweep(&root, SystemTime::now());
        assert!(!session_exists(&root, &deleted));
        assert!(session_exists(&root, &chat));
    }

    const FOREVER: HistoryRetentionConfig = HistoryRetentionConfig {
        retention_days: KEEP_FOREVER,
    };

    /// Marks a chat as deleted without removing it, as Harn's local server can.
    fn mark_deleted(root: &str, id: &str) {
        let store = open_canonical_store(canonical_session_store_path(root)).unwrap();
        block_on(store.soft_delete(id)).unwrap();
    }

    #[test]
    fn a_deleted_chat_goes_even_when_history_is_kept_forever() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let (deleted, chat) = (seed_session(&root), seed_session(&root));
        mark_deleted(&root, &deleted);
        let files = |id: &str| {
            [
                dir.join(format!(".burin/conversations/{id}.feedback.jsonl")),
                dir.join(format!(".burin/logs/{id}.md")),
            ]
        };
        let now = SystemTime::now();
        for path in files(&deleted).iter().chain(&files(&chat)) {
            touch_with_age(path, now, days(0));
        }

        let receipt = sweep_project(&root, &FOREVER, now);

        assert_eq!(receipt.session_store.hard_deleted, 1, "{receipt:?}");
        assert!(!session_exists(&root, &deleted));
        assert!(files(&deleted).iter().all(|path| !path.exists()));
        assert!(session_exists(&root, &chat));
        assert!(files(&chat).iter().all(|path| path.exists()));
    }

    #[test]
    fn a_deleted_chat_stays_while_a_window_of_either_app_has_it_open() {
        for program in [OpenIn::Terminal, OpenIn::MacApp] {
            for config in [FOREVER, HistoryRetentionConfig::default()] {
                let dir = tempdir();
                let root = dir.to_string_lossy().into_owned();
                let chat = seed_session(&root);
                mark_deleted(&root, &chat);
                let much_later = SystemTime::now() + days(400);

                let window = OpenChat::claim(&root, &chat, program).expect("window");
                sweep_project(&root, &config, much_later);
                assert!(session_exists(&root, &chat), "{program:?}");

                drop(window);
                sweep_project(&root, &config, much_later);
                assert!(!session_exists(&root, &chat), "{program:?}");
            }
        }
    }

    #[test]
    fn a_store_with_more_chats_than_one_page_is_swept_whole() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let count = harn_session_store::MAX_READ_BATCH + 1;
        seed_session(&root);
        {
            let store = open_canonical_store(canonical_session_store_path(&root)).unwrap();
            for _ in 1..count {
                block_on(store.create(harn_session_store::CreateSession::default())).unwrap();
            }
        }
        let receipt = sweep(&root, SystemTime::now() + days(45));
        assert_eq!(receipt.session_store.hard_deleted, count);
    }

    #[test]
    fn clear_keeps_the_files_when_the_chats_cannot_be_read() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let chat = seed_closed_session(&root);
        let spool = dir.join(".burin/tool-results/keep.txt");
        fs::create_dir_all(spool.parent().unwrap()).unwrap();
        fs::write(&spool, "output").unwrap();
        let set_status = |status: &str| {
            let database = canonical_session_store_path(&root);
            assert!(database.starts_with(std::env::temp_dir()), "{database:?}");
            rusqlite::Connection::open(database)
                .unwrap()
                .execute_batch(&format!(
                    "PRAGMA ignore_check_constraints = ON;
                     UPDATE sessions SET status = '{status}' WHERE id = '{chat}';"
                ))
                .unwrap();
        };
        set_status("unreadable");

        let receipt = clear_project(&root, None, SystemTime::now());

        assert_eq!(receipt.outcome, RetentionOutcome::Blocked, "{receipt:?}");
        assert!(!receipt.errors.is_empty());
        assert!(spool.exists());

        set_status("closed");
        let receipt = clear_project(&root, None, SystemTime::now());
        assert!(receipt.errors.is_empty(), "{receipt:?}");
        assert_eq!(receipt.session_store.hard_deleted, 1);
        assert!(!spool.exists());
    }

    #[test]
    fn clear_empties_a_store_with_more_chats_than_one_page() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        {
            let store = open_canonical_store(canonical_session_store_path(&root)).unwrap();
            for _ in 0..=harn_session_store::MAX_READ_BATCH {
                block_on(store.create(harn_session_store::CreateSession::default())).unwrap();
            }
        }

        let receipt = clear_project(&root, None, SystemTime::now());

        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert_eq!(
            receipt.session_store.hard_deleted,
            harn_session_store::MAX_READ_BATCH + 1
        );
    }

    #[test]
    fn clear_removes_the_whole_record_and_lists_what_went() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now();
        touch_with_age(&dir.join(".burin/tool-results/a.txt"), now, days(0));
        touch_with_age(&dir.join(".burin/tool-diffs/diff-a.diff"), now, days(0));
        touch_with_age(
            &dir.join(".burin/logs/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md"),
            now,
            days(0),
        );
        let image = format!(".burin/chat-assets/{}.png", "a1".repeat(32));
        touch_with_age(&dir.join(image), now, days(0));
        for name in OLD_FILES {
            touch_with_age(&dir.join(".burin").join(name), now, days(0));
        }
        fs::write(dir.join(".burin/input-history.ndjson"), "\"hi\"\n").unwrap();
        let session = seed_closed_session(&root);

        let receipt = clear_project(&root, None, now);

        assert_eq!(receipt.outcome, RetentionOutcome::Cleared, "{receipt:?}");
        assert!(receipt.errors.is_empty(), "{:?}", receipt.errors);
        assert!(receipt.input_history_cleared);
        assert!(receipt.chat_assets_cleared);
        assert!(receipt.kept.is_empty(), "{:?}", receipt.kept);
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
        for name in OLD_FILES {
            let folder = dir.join(".burin").join(name);
            assert!(!folder.parent().unwrap().exists(), "{name}");
        }
        assert!(!dir.join(".burin/input-history.ndjson").exists());
        assert_eq!(
            receipt.removed_paths.len(),
            9,
            "{:?}",
            receipt.removed_paths
        );
        // The receipt itself survives the clear so the user can see it ran.
        assert_eq!(
            read_receipt(&root).unwrap().outcome,
            RetentionOutcome::Cleared
        );
    }

    /// What people typed or pasted, as both apps have saved it.
    const OLD_FILES: [&str; 9] = [
        "composer-pastes/paste-pb-3.txt",
        "composer-pastes/paste-pb-3-1.txt",
        "rejected-edits/001-Widget.swift.rejected.json",
        "chat-history/0D5F2C1E-3B4A-4C5D-8E6F-7A8B9C0D1E2F.json",
        "conversations/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.json",
        "conversations/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.ndjson",
        "conversations/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.feedback.jsonl",
        "conversations/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.feedback.jsonl.lock",
        "conversations/0D5F2C1E-3B4A-4C5D-8E6F-7A8B9C0D1E2F.json",
    ];

    #[test]
    fn a_chat_open_in_another_window_survives_every_cleanup() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let parent = seed_session(&root);
        let open = seed_sub_session(&root, &parent);
        let other = seed_session(&root);
        let window = OpenChat::claim(&root, &open, OpenIn::Terminal).expect("window");
        let much_later = SystemTime::now() + days(400);

        sweep(&root, much_later);
        assert!(session_exists(&root, &open));
        assert!(session_exists(&root, &parent), "its parts stay with it");
        assert!(!session_exists(&root, &other));

        let notes = dir.join(format!(".burin/conversations/{open}.feedback.jsonl"));
        touch_with_age(&notes, much_later, days(0));
        let in_mac_app = seed_session(&root);
        let mac_window = OpenChat::claim(&root, &in_mac_app, OpenIn::MacApp).expect("window");
        let summary = clear_project(&root, None, much_later).summary();
        assert!(session_exists(&root, &open));
        assert!(session_exists(&root, &in_mac_app));
        assert!(notes.exists());
        for place in ["a terminal window", "the Mac app"] {
            let note = format!("1 conversation(s) open in {place}. To remove them, close them");
            assert!(summary.contains(&note), "{summary}");
        }

        drop((window, mac_window));
        clear_project(&root, None, much_later);
        assert!(!session_exists(&root, &open));
        assert!(!notes.exists());
    }

    #[test]
    fn clear_keeps_the_files_of_the_open_conversation() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let old = seed_closed_session(&root);
        let open = seed_session(&root);
        let later = SystemTime::now() + days(1);
        let file = |name: &str| dir.join(".burin").join(name);
        let mine = [
            format!("conversations/{open}.feedback.jsonl"),
            "composer-pastes/paste-pb-2.txt".to_string(),
            "rejected-edits/002-b.rs.rejected.json".to_string(),
            "tool-results/new.txt".to_string(),
        ];
        let gone = [
            format!("conversations/{old}.feedback.jsonl"),
            "composer-pastes/paste-pb-1.txt".to_string(),
            "rejected-edits/001-a.rs.rejected.json".to_string(),
            "tool-results/old.txt".to_string(),
        ];
        // An id the sessions no longer name cannot be told from a stranger's.
        let unknown = "conversations/session-of-nobody.feedback.jsonl";
        for name in &mine {
            touch_with_age(&file(name), later, days(0));
        }
        for name in &gone {
            touch_with_age(&file(name), later, days(10));
        }
        touch_with_age(&file(unknown), later, days(10));

        let receipt = clear_project(&root, Some(&open), later);

        assert!(receipt.errors.is_empty(), "{receipt:?}");
        for name in mine.iter().map(String::as_str).chain([unknown]) {
            assert!(file(name).exists(), "{name}");
        }
        for name in &gone {
            assert!(!file(name).exists(), "{name}");
        }
        let summary = receipt.summary();
        for folder in [
            "composer-pastes",
            "rejected-edits",
            "tool-results",
            "conversations",
        ] {
            let note = format!(
                "{} has files the open conversation may still need",
                file(folder).display()
            );
            assert!(summary.contains(&note), "{summary}");
        }
        assert!(
            summary.contains("conversations has files that match no saved conversation"),
            "{summary}"
        );
    }

    /// Files with names Burin does not use, in the folders it cleans.
    const NOT_BURINS: [&str; 12] = [
        "composer-pastes/paste.txt",
        "composer-pastes/paste-pb-3-draft.txt",
        "rejected-edits/Widget.swift.rejected.json",
        "chat-history/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.json",
        "conversations/meeting.json",
        "conversations/0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.md",
        "tool-results/notes.md",
        "tool-results/my notes.txt",
        "tool-diffs/mine.diff",
        "logs/server.log",
        "logs/notes.md",
        "chat-assets/photo.png",
    ];

    #[test]
    fn cleanup_keeps_files_burin_did_not_write() {
        let dir = tempdir();
        let root = dir.to_string_lossy().into_owned();
        let now = SystemTime::now() + days(45);
        for name in NOT_BURINS {
            touch_with_age(&dir.join(".burin").join(name), now, days(400));
        }
        touch_with_age(
            &dir.join(".burin/tool-results/call_1-2.txt"),
            now,
            days(400),
        );
        touch_with_age(&dir.join(".burin/tool-diffs/diff.diff"), now, days(400));

        let swept = sweep_project(&root, &HistoryRetentionConfig::default(), now);
        assert_eq!(swept.tool_results_removed, 1, "{swept:?}");
        assert_eq!(swept.tool_diffs_removed, 1, "{swept:?}");
        let cleared = clear_project(&root, None, now);
        assert!(cleared.errors.is_empty(), "{cleared:?}");
        for folder in [
            "tool-results",
            "tool-diffs",
            "logs",
            "chat-assets",
            "composer-pastes",
            "rejected-edits",
            "chat-history",
        ] {
            let path = dir.join(".burin").join(folder);
            let note = format!("{} has files Burin did not write", path.display());
            assert!(cleared.summary().contains(&note), "{}", cleared.summary());
        }

        for name in NOT_BURINS {
            assert!(dir.join(".burin").join(name).exists(), "{name}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn cleanup_removes_nothing_behind_a_link() {
        use std::os::unix::fs::symlink;
        let now = SystemTime::now() + days(45);
        for (linked, behind) in [
            (".burin", "other"),
            (".burin/tool-results", "other"),
            (".burin/conversations", "other"),
            // Another folder of the project is no more Burin's to clean.
            (".burin", "project/src"),
        ] {
            let temp = tempdir();
            let (project, other) = (temp.join("project"), temp.join(behind));
            fs::create_dir(&project).unwrap();
            let conversation = "0d5f2c1e-3b4a-4c5d-8e6f-7a8b9c0d1e2f.json";
            let kept: Vec<PathBuf> = [
                "old.txt",
                "tool-results/old.txt",
                "input-history.ndjson",
                conversation,
                "composer-pastes/paste-pb-1.txt",
            ]
            .iter()
            .map(|name| other.join(name))
            .collect();
            let inside = fs::canonicalize(&*temp).unwrap();
            for path in &kept {
                touch_with_age(path, now, days(400));
                assert!(fs::canonicalize(path).unwrap().starts_with(&inside));
            }
            // The project itself may be opened through a link.
            let opened = temp.join("opened");
            symlink(&project, &opened).unwrap();
            fs::create_dir_all(project.join(linked).parent().unwrap()).unwrap();
            symlink(&other, project.join(linked)).unwrap();
            let root = opened.to_string_lossy().into_owned();

            let swept = sweep_project(&root, &HistoryRetentionConfig::default(), now);
            let cleared = clear_project(&root, None, now);

            // Age alone never removes a conversation, so the sweep has no
            // reason to name that folder.
            let reports = if linked == ".burin/conversations" {
                assert!(swept.kept.is_empty(), "{swept:?}");
                vec![cleared]
            } else {
                vec![swept, cleared]
            };
            for receipt in reports {
                let note = format!(
                    "{} is a link; replace it with a real folder",
                    opened.join(linked).display()
                );
                assert_eq!(receipt.kept, [note.as_str()], "{receipt:?}");
                assert!(receipt.summary().contains(&note), "{}", receipt.summary());
            }
            for path in &kept {
                assert!(path.exists(), "{linked}: {}", path.display());
            }
        }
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
        assert!(after.contains("nothing unused for 30 days"), "{after}");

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
