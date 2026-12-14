//! The folders the assistant may read, edit and start workers in.
//!
//! One list, kept in the workspace-trust ledger rather than beside it: a
//! consented folder is a `trusted` entry the person recorded, so `/trust`,
//! `permissions trust --show` and the IDE all see the same answer. Worktrees
//! Burin derived from a trusted checkout (`derivedFrom`) are not consented
//! folders; they inherit their parent's grant and are never listed.
//!
//! The ledger also records that the person answered the first-run card, under
//! the top-level `folderConsent` key, so a "No" is not asked again. Only Rust
//! writes this file (the IDE mutates it through the same bindings), so the key
//! survives every write.
//!
//! Every root is admitted by [`admit_folder`]: the home folder, anything that
//! contains it, the filesystem root and over-broad system folders are refused
//! however they are spelled, and a refused entry already in the ledger is
//! never reported as consented.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use super::{
    read_trust_ledger, record_workspace_trust_at, trust_entries_mut, update_trust_ledger,
    workspace_trust_path, TrustDecision,
};

/// The ledger's top-level key for the first-run answer.
const CONSENT_KEY: &str = "folderConsent";

/// Folders directly under home that hold personal data, not code. Discovery
/// never looks inside them, so nothing in them is pre-listed. Hidden folders
/// (`.ollama`, `.cache/huggingface`, `.Trash`) are skipped as a class.
const PERSONAL_HOME_FOLDERS: &[&str] = &[
    "Applications",
    "Creative Cloud Files",
    "Desktop",
    "Documents",
    "Downloads",
    "Dropbox",
    "Google Drive",
    "Library",
    "Mail",
    "Movies",
    "Music",
    "OneDrive",
    "Photos",
    "Pictures",
    "Public",
    "Videos",
    "iCloud Drive",
    "models",
    "snap",
];

/// Folders that are build output or dependencies at any depth.
const NEVER_DESCEND: &[&str] = &["node_modules", "target", "vendor", "Pods", "__pycache__"];

/// The person's answer to the first-run card.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConsentAnswer {
    Yes,
    No,
}

impl ConsentAnswer {
    fn as_str(self) -> &'static str {
        match self {
            Self::Yes => "yes",
            Self::No => "no",
        }
    }
}

/// How much of the home folder discovery may look at.
#[derive(Clone, Copy, Debug)]
pub struct DiscoveryLimits {
    /// Levels below home, so `~/projects/org/repo` is depth 3.
    pub max_depth: usize,
    /// Directories read before giving up.
    pub max_dirs: usize,
    /// Wall time before giving up.
    pub deadline: Duration,
    /// Repositories returned at most.
    pub max_results: usize,
}

impl Default for DiscoveryLimits {
    fn default() -> Self {
        Self {
            max_depth: 3,
            max_dirs: 4_000,
            deadline: Duration::from_millis(1_500),
            max_results: 30,
        }
    }
}

/// What discovery found, and whether it stopped early.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Discovery {
    pub repos: Vec<PathBuf>,
    /// True when a limit cut the walk short, so more repos may exist.
    pub truncated: bool,
}

/// Git repositories under `home` worth offering on the first-run card.
///
/// A candidate is a directory with a `.git` directory: a main checkout. A
/// `.git` file (a linked worktree or a submodule) is skipped, and a found
/// repository is not searched further. Links are not followed. Hidden and
/// personal folders are never entered. Paths come back resolved.
pub fn discover_repositories(home: &Path, limits: DiscoveryLimits) -> Discovery {
    let started = Instant::now();
    let mut found = Discovery::default();
    let home = dunce::canonicalize(home).unwrap_or_else(|_| home.to_path_buf());
    let mut queue = VecDeque::from([(home, 0usize)]);
    let mut read = 0usize;
    while let Some((dir, depth)) = queue.pop_front() {
        if read >= limits.max_dirs || started.elapsed() >= limits.deadline {
            found.truncated = true;
            break;
        }
        read += 1;
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        let mut children = Vec::new();
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if !kind.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            if name.starts_with('.')
                || NEVER_DESCEND.contains(&name)
                || (depth == 0 && PERSONAL_HOME_FOLDERS.contains(&name))
            {
                continue;
            }
            children.push(entry.path());
        }
        children.sort();
        for child in children {
            let git = child.join(".git");
            match std::fs::symlink_metadata(&git) {
                Ok(meta) if meta.is_dir() => {
                    found.repos.push(child);
                    if found.repos.len() >= limits.max_results {
                        found.truncated = true;
                        return found;
                    }
                }
                Ok(_) => {}
                Err(_) if depth + 1 < limits.max_depth => queue.push_back((child, depth + 1)),
                Err(_) => {}
            }
        }
    }
    found
}

/// Resolve and admit one folder the person named.
///
/// `~` and `~/…` expand against `home`. The folder must exist. Refused: the
/// home folder, any folder that contains it, the filesystem root, and the
/// system folders `sandbox_roots` calls too broad.
pub fn admit_folder(raw: &str, home: Option<&Path>) -> Result<PathBuf> {
    let canonical = resolve_folder(raw, home)?;
    let resolved_home = home.and_then(|home| dunce::canonicalize(home).ok());
    if let Some(home) = resolved_home.as_deref().or(home) {
        if home.starts_with(&canonical) {
            return Err(anyhow!(
                "{} is your home folder or contains it; name a project folder inside it",
                shown(&canonical, Some(home))
            ));
        }
    }
    let text = canonical
        .to_str()
        .ok_or_else(|| anyhow!("{} is not a UTF-8 path", canonical.display()))?;
    burin_tui_util::sandbox_roots::validate_external_read_root(
        "folder",
        text,
        resolved_home.as_deref().or(home),
    )
    .map_err(|_| {
        anyhow!(
            "{} is too broad; name a project folder",
            shown(&canonical, home)
        )
    })?;
    Ok(canonical)
}

/// The existing folder `raw` names, with `~` expanded and links resolved.
/// Admits nothing: [`admit_folder`] decides whether it may be consented.
pub fn resolve_folder(raw: &str, home: Option<&Path>) -> Result<PathBuf> {
    let raw = raw.trim();
    if raw.is_empty() {
        return Err(anyhow!("name a folder"));
    }
    let expanded = expand_home(raw, home)?;
    if !expanded.is_absolute() {
        return Err(anyhow!("{raw} is not a full path; start it with ~/ or /"));
    }
    let canonical = dunce::canonicalize(&expanded)
        .map_err(|_| anyhow!("{} does not exist", shown(&expanded, home)))?;
    if !canonical.is_dir() {
        return Err(anyhow!("{} is not a folder", shown(&canonical, home)));
    }
    Ok(canonical)
}

/// The consented folders, from the live ledger.
pub fn consented_folders() -> Vec<PathBuf> {
    consented_folders_at(
        &workspace_trust_path(),
        burin_tui_util::paths::home_dir().as_deref(),
    )
}

/// The consented folders in `ledger`: trusted entries the person recorded,
/// that still exist and still pass [`admit_folder`], outside Burin's own home,
/// with nested entries folded into the folder that contains them.
pub fn consented_folders_at(ledger: &Path, home: Option<&Path>) -> Vec<PathBuf> {
    let burin_home =
        burin_tui_util::paths::burin_home().map(|path| dunce::canonicalize(&path).unwrap_or(path));
    let mut roots: Vec<PathBuf> = read_trust_ledger(ledger)
        .get("entries")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|entry| entry.get("trustLevel").and_then(Value::as_str) == Some("trusted"))
        .filter(|entry| entry.get("derivedFrom").is_none_or(Value::is_null))
        .filter_map(|entry| entry.get("path").and_then(Value::as_str))
        .filter_map(|path| admit_folder(path, home).ok())
        .filter(|path| {
            burin_home
                .as_deref()
                .is_none_or(|burin| !path.starts_with(burin))
        })
        .collect();
    roots.sort();
    roots.dedup();
    let mut folded: Vec<PathBuf> = Vec::new();
    for root in roots {
        if !folded.iter().any(|kept| root.starts_with(kept)) {
            folded.push(root);
        }
    }
    folded
}

/// Whether the person has answered the first-run card, either way.
pub fn consent_answered() -> bool {
    consent_answered_at(&workspace_trust_path())
}

pub fn consent_answered_at(ledger: &Path) -> bool {
    read_trust_ledger(ledger)
        .get(CONSENT_KEY)
        .and_then(|consent| consent.get("answer"))
        .and_then(Value::as_str)
        .is_some()
}

/// Record the first-run answer. `Yes` trusts every folder in `folders`, after
/// admitting all of them: one refused folder refuses the whole answer, so the
/// person never gets a partial list they did not see.
pub fn record_consent(
    folders: &[PathBuf],
    answer: ConsentAnswer,
    now_iso: &str,
) -> Result<Vec<PathBuf>> {
    record_consent_at(
        &workspace_trust_path(),
        folders,
        answer,
        burin_tui_util::paths::home_dir().as_deref(),
        now_iso,
    )
}

pub fn record_consent_at(
    ledger: &Path,
    folders: &[PathBuf],
    answer: ConsentAnswer,
    home: Option<&Path>,
    now_iso: &str,
) -> Result<Vec<PathBuf>> {
    let admitted = match answer {
        ConsentAnswer::Yes => folders
            .iter()
            .map(|folder| admit_folder(&folder.to_string_lossy(), home))
            .collect::<Result<Vec<_>>>()?,
        ConsentAnswer::No => Vec::new(),
    };
    for folder in &admitted {
        record_workspace_trust_at(
            ledger,
            &folder.to_string_lossy(),
            TrustDecision::Trust,
            now_iso,
        )?;
    }
    update_trust_ledger(ledger, |document| {
        trust_entries_mut(document);
        document[CONSENT_KEY] = json!({"answer": answer.as_str(), "answeredAt": now_iso});
        Ok(())
    })?;
    Ok(admitted)
}

/// The outcome of a list edit, worded for the person.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FolderEdit {
    pub folder: PathBuf,
    /// False when the list already said so.
    pub changed: bool,
}

/// Add one folder to the list.
pub fn add_folder(raw: &str, now_iso: &str) -> Result<FolderEdit> {
    add_folder_at(
        &workspace_trust_path(),
        raw,
        burin_tui_util::paths::home_dir().as_deref(),
        now_iso,
    )
}

pub fn add_folder_at(
    ledger: &Path,
    raw: &str,
    home: Option<&Path>,
    now_iso: &str,
) -> Result<FolderEdit> {
    let folder = admit_folder(raw, home)?;
    if consented_folders_at(ledger, home)
        .iter()
        .any(|root| folder.starts_with(root))
    {
        return Ok(FolderEdit {
            folder,
            changed: false,
        });
    }
    record_workspace_trust_at(
        ledger,
        &folder.to_string_lossy(),
        TrustDecision::Trust,
        now_iso,
    )?;
    Ok(FolderEdit {
        folder,
        changed: true,
    })
}

/// Take one folder off the list. The folder is recorded untrusted, so a
/// later discovery or worktree cannot quietly bring it back.
pub fn remove_folder(raw: &str, now_iso: &str) -> Result<FolderEdit> {
    remove_folder_at(
        &workspace_trust_path(),
        raw,
        burin_tui_util::paths::home_dir().as_deref(),
        now_iso,
    )
}

pub fn remove_folder_at(
    ledger: &Path,
    raw: &str,
    home: Option<&Path>,
    now_iso: &str,
) -> Result<FolderEdit> {
    let expanded = expand_home(raw.trim(), home)?;
    let folder = dunce::canonicalize(&expanded).unwrap_or(expanded);
    let roots = consented_folders_at(ledger, home);
    if !roots.contains(&folder) {
        if let Some(parent) = roots.iter().find(|root| folder.starts_with(root)) {
            return Err(anyhow!(
                "{} is inside {}, which Burin may use; remove {} instead",
                shown(&folder, home),
                shown(parent, home),
                shown(parent, home)
            ));
        }
        return Ok(FolderEdit {
            folder,
            changed: false,
        });
    }
    record_workspace_trust_at(
        ledger,
        &folder.to_string_lossy(),
        TrustDecision::Distrust,
        now_iso,
    )?;
    Ok(FolderEdit {
        folder,
        changed: true,
    })
}

/// Whether the person's own typed `words` name the folder `raw`.
///
/// The list is an authority key, so an agent may change it only for a folder
/// the person wrote themselves. A path the model read in a file, a tool result
/// or a worker's report is not in `words` and is refused here. Each
/// whitespace-separated token that starts with `~` or `/` (after quotes,
/// backticks and punctuation are trimmed) is a candidate; it names `raw` when
/// both spell the same folder, compared canonically when both exist and
/// lexically otherwise, so a folder already gone can still be removed.
pub fn named_in_words(words: &[String], raw: &str, home: Option<&Path>) -> bool {
    let Some(target) = comparable(raw.trim(), home) else {
        return false;
    };
    words
        .iter()
        .flat_map(|text| text.split_whitespace())
        .map(|token| token.trim_matches(|c: char| "\"'`,.;:!?()[]{}<>".contains(c)))
        .filter(|token| token.starts_with('~') || token.starts_with('/'))
        .filter_map(|token| comparable(token, home))
        .any(|named| named == target)
}

fn comparable(raw: &str, home: Option<&Path>) -> Option<PathBuf> {
    let expanded = expand_home(raw.trim_end_matches('/'), home).ok()?;
    if !expanded.is_absolute() {
        return None;
    }
    Some(dunce::canonicalize(&expanded).unwrap_or(expanded))
}

/// The consented folder that holds `path`, if any.
pub fn containing_folder<'a>(path: &Path, roots: &'a [PathBuf]) -> Option<&'a PathBuf> {
    let path = dunce::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    roots.iter().find(|root| path.starts_with(root))
}

/// `path` as the person would write it: `~/…` under home.
pub fn shown(path: &Path, home: Option<&Path>) -> String {
    home.and_then(|home| {
        let home = dunce::canonicalize(home).unwrap_or_else(|_| home.to_path_buf());
        path.strip_prefix(&home).ok().map(|rest| {
            if rest.as_os_str().is_empty() {
                "~".to_string()
            } else {
                format!("~/{}", rest.display())
            }
        })
    })
    .unwrap_or_else(|| path.display().to_string())
}

fn expand_home(raw: &str, home: Option<&Path>) -> Result<PathBuf> {
    let rest = if raw == "~" {
        Some("")
    } else {
        raw.strip_prefix("~/")
    };
    match rest {
        Some(rest) => {
            let home = home.ok_or_else(|| anyhow!("no home folder is set"))?;
            Ok(if rest.is_empty() {
                home.to_path_buf()
            } else {
                home.join(rest)
            })
        }
        None => Ok(PathBuf::from(raw)),
    }
}

#[cfg(test)]
#[path = "folder_consent_tests.rs"]
mod tests;
