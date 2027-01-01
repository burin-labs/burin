//! Project-local `.burin/` directory ownership.
//!
//! ONE owner for the invariant "a project-local `.burin/` directory exists, is
//! self-ignoring, and is private to its owner". Every site that creates a
//! project-local `.burin/` routes through [`ensure_project_burin_dir`] or
//! [`ensure_project_burin_subdir`] instead of calling `create_dir_all` on a
//! hand-built `.burin` path.
//!
//! # The ignore invariant
//!
//! A project-local `.burin/` always carries a generated `.burin/.gitignore`
//! that **ignores everything by default** and re-includes only the shared
//! project context a team deliberately commits.
//!
//! Default-deny is the load-bearing half. Burin writes agent state into
//! arbitrary user repositories that never added a `.burin/` ignore rule:
//! conversations, presence leases, spooled tool output, LLM caches, harnpack
//! receipts, and whole managed git worktrees under `.burin/worktrees/`. With an
//! enumerate-what-to-ignore list, every new artifact kind leaks into the user's
//! `git status` until someone remembers to add a row — and leaks into every
//! ignore-aware file scan, where a nested checkout under `.burin/worktrees/`
//! dominates the match set. Denying by default means a new artifact is private
//! the day it is invented, and only a deliberately shared one needs a catalog
//! row.
//!
//! # The permission invariant
//!
//! Every directory this module creates under `.burin/` is owner-only (`0700`),
//! via [`crate::private_state`]. `.burin/` holds a session's whole working
//! record — transcripts, feedback, prompt history, usage — and in a coding
//! agent that means every tool call and tool *output*, so file contents and
//! command output from the user's machine. Created with the default umask it
//! lands at `0755`, readable by any other local account on the host (#5747).
//!
//! Directory mode is the load-bearing half of that fix for the same reason
//! default-deny is the load-bearing half of the ignore marker: it does not
//! depend on every future write site remembering. A new artifact kind is
//! private the day it is invented.
//!
//! `~/.burin` is the user's home configuration directory, NOT project-local.
//! It must never receive this marker — writing `*` there would ignore the
//! user's own config. Nothing in this module accepts a home path; callers pass
//! a project root.
//!
//! # Scope limit: repositories that exclude `.burin` at the root
//!
//! Git and the `ignore` crate cannot re-include a path whose parent directory
//! is excluded. A repository whose own `.gitignore` excludes `.burin`
//! wholesale (`.burin/`, `.burin*/`, `**/.burin*/`) therefore stops the walker
//! before it ever descends, and the nested re-includes this module emits
//! cannot take effect — every `.burin/` path stays invisible there, shared
//! context included.
//!
//! So the marker governs `.burin/` only in repositories that do not already
//! exclude it at the root, which is the case it exists for: an arbitrary user
//! project that never had a `.burin/` rule. Burin's own development
//! repositories do exclude it wholesale, and that is a deliberate choice left
//! alone — rewriting those root rules into per-path negations would recreate
//! the parallel, drift-prone ignore maintenance this catalog exists to remove.
//! Code that must read shared context out of `.burin/` in such a repository
//! cannot rely on an ignore-aware scan finding it and has to bypass the
//! project ignore stack explicitly.
//!
//! # One catalog, two readers
//!
//! The artifact list is data, not code. It lives in
//! `Sources/BurinCore/Resources/burin-artifact-catalog.json` and is the single
//! owner. This module compiles it in with `include_str!` and parses it once;
//! the Swift IDE reads the same file through `Bundle.module` in
//! `BurinArtifactCatalog`. Both render the marker with the same rules, so a
//! `.burin/` created by the TUI and one created by the IDE are byte-identical
//! and neither host rewrites the other's file. Vendoring the path the way
//! `harn-static-check-capabilities.json` is already vendored keeps the data
//! compiled in: there is no runtime load path and no new failure mode, and a
//! moved file is a compile error rather than a silent empty catalog.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use serde::Deserialize;

/// The one classification of project-local `.burin/` artifacts, shared with the
/// Swift IDE.
const ARTIFACT_CATALOG_JSON: &str =
    include_str!("../../../../Sources/BurinCore/Resources/burin-artifact-catalog.json");

/// How a catalog row addresses the filesystem. Explicit rather than encoded in
/// a trailing slash, because the ignore-file writer emits a different pattern
/// shape for each.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ArtifactKind {
    File,
    Directory,
    /// A glob (e.g. `personas/**/events.ndjson`) that is neither.
    Pattern,
}

/// Whether a row is shared project context a team commits, or local state the
/// default-deny rule already covers.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum ArtifactTracking {
    SharedContext,
    MachineCache,
    LocalState,
}

#[derive(Clone, Debug, Deserialize)]
pub struct ArtifactRule {
    /// Path under `.burin/`, without a trailing slash even for directories.
    pub path: String,
    pub kind: ArtifactKind,
    pub tracking: ArtifactTracking,
    #[allow(dead_code)]
    pub description: String,
}

impl ArtifactRule {
    /// Display form: directories keep the trailing slash readers expect.
    #[must_use]
    pub fn relative_path(&self) -> String {
        match self.kind {
            ArtifactKind::Directory => format!("{}/", self.path),
            _ => self.path.clone(),
        }
    }
}

/// The literal text of the generated marker, so the file's format has exactly
/// one description shared by both readers rather than a copy per language.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkerFormat {
    /// First line, and the ownership sentinel: a `.burin/.gitignore` that does
    /// not start with this was written by a human and is never overwritten.
    header: String,
    /// Emitted verbatim after the header, through the default-deny `*` that
    /// also keeps the generated marker itself local.
    preamble: Vec<String>,
    nested_carve_out_comment: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArtifactCatalog {
    #[allow(dead_code)]
    schema_version: u32,
    marker: MarkerFormat,
    artifacts: Vec<ArtifactRule>,
}

/// The compiled-in catalog, parsed once.
///
/// A parse failure here is a corrupt checked-in data file, not a runtime
/// condition, so it panics rather than degrading to an empty catalog — an empty
/// catalog would render a bare `*` and ignore the shared context the file
/// exists to keep committable. `catalog_parses_and_is_well_formed` pins it at
/// test time.
fn catalog() -> &'static ArtifactCatalog {
    static CATALOG: OnceLock<ArtifactCatalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        let parsed: ArtifactCatalog = serde_json::from_str(ARTIFACT_CATALOG_JSON)
            .expect("burin-artifact-catalog.json is malformed");
        assert!(
            parsed
                .artifacts
                .iter()
                .any(|rule| rule.tracking == ArtifactTracking::SharedContext),
            "burin-artifact-catalog.json declares no shared context"
        );
        parsed
    })
}

/// Every classified project-local `.burin/` artifact, in catalog order.
#[must_use]
pub fn artifacts() -> &'static [ArtifactRule] {
    catalog().artifacts.as_slice()
}

fn rules_tracked_as(tracking: ArtifactTracking) -> impl Iterator<Item = &'static ArtifactRule> {
    artifacts()
        .iter()
        .filter(move |rule| rule.tracking == tracking)
}

/// Render the generated `.burin/.gitignore` body.
///
/// Deny everything, re-include the shared context, then carve back out any
/// local artifact that happens to live *inside* a shared directory (e.g.
/// `personas/state/` under an otherwise-committed `personas/`). Git applies the
/// last matching pattern, so ordering here is the precedence.
///
/// Kept byte-identical with `BurinArtifactCatalog.burinGitignoreContents`.
#[must_use]
pub fn gitignore_contents() -> String {
    let marker = &catalog().marker;
    let mut lines = vec![marker.header.clone()];
    lines.extend(marker.preamble.iter().cloned());

    let mut shared: Vec<&ArtifactRule> =
        rules_tracked_as(ArtifactTracking::SharedContext).collect();
    shared.sort_by(|a, b| a.path.cmp(&b.path));
    for rule in shared {
        if rule.kind == ArtifactKind::Directory {
            // Re-including a path inside an excluded directory requires
            // re-including the directory itself first, then its contents.
            lines.push(format!("!{}/", rule.path));
            lines.push(format!("!{}/**", rule.path));
        } else {
            lines.push(format!("!{}", rule.path));
        }
    }

    let mut nested: Vec<String> = rules_tracked_as(ArtifactTracking::MachineCache)
        .chain(rules_tracked_as(ArtifactTracking::LocalState))
        .map(ArtifactRule::relative_path)
        .filter(|entry| nested_under_shared_dir(entry))
        .collect();
    nested.sort();
    if !nested.is_empty() {
        lines.push(marker.nested_carve_out_comment.clone());
        lines.extend(nested);
    }

    let mut body = lines.join("\n");
    body.push('\n');
    body
}

/// True when `entry` lives under one of the shared-context directories, and so
/// would be re-included by that directory's `!dir/**` unless carved back out.
fn nested_under_shared_dir(entry: &str) -> bool {
    rules_tracked_as(ArtifactTracking::SharedContext)
        .filter(|rule| rule.kind == ArtifactKind::Directory)
        .any(|rule| entry.starts_with(&format!("{}/", rule.path)))
}

/// Every path under `<project_root>/.burin` that is not shared project context,
/// relative to `project_root`: caches, indexes, transcripts and other machine
/// or session state, including local state nested inside a shared directory.
///
/// A copy of the project that must carry what the agent reads (rules, skills,
/// memories, project policy) but not what this machine accumulated leaves
/// exactly these out. An absent `.burin` has none.
pub fn local_state_paths(project_root: impl AsRef<Path>) -> io::Result<Vec<PathBuf>> {
    let burin = project_burin_dir(&project_root);
    let entries = match fs::read_dir(&burin) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let relative = |path: &str| PathBuf::from(".burin").join(path);
    let mut local = Vec::new();
    for entry in entries {
        let name = entry?.file_name().to_string_lossy().into_owned();
        let shared =
            rules_tracked_as(ArtifactTracking::SharedContext).find(|rule| rule.path == name);
        let Some(shared) = shared else {
            local.push(relative(&name));
            continue;
        };
        if shared.kind != ArtifactKind::Directory {
            continue;
        }
        for rule in rules_tracked_as(ArtifactTracking::MachineCache)
            .chain(rules_tracked_as(ArtifactTracking::LocalState))
            .filter(|rule| rule.path.starts_with(&format!("{name}/")))
        {
            match rule.kind {
                ArtifactKind::Pattern => {
                    local.extend(
                        pattern_matches(&burin, &rule.path)?
                            .into_iter()
                            .map(|path| PathBuf::from(".burin").join(path)),
                    );
                }
                _ if burin.join(&rule.path).exists() => local.push(relative(&rule.path)),
                _ => {}
            }
        }
    }
    local.sort();
    Ok(local)
}

/// Files under `burin` matching a catalog pattern of the form `<dir>/**/<name>`,
/// relative to `burin`. The catalog test pins every nested pattern to that form.
fn pattern_matches(burin: &Path, pattern: &str) -> io::Result<Vec<PathBuf>> {
    let (prefix, name) = pattern
        .split_once("/**/")
        .filter(|(_, name)| !name.contains('/') && !name.contains('*'))
        .ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported .burin artifact pattern `{pattern}`"),
            )
        })?;
    let mut found = Vec::new();
    let mut pending = vec![PathBuf::from(prefix)];
    while let Some(dir) = pending.pop() {
        let entries = match fs::read_dir(burin.join(&dir)) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        for entry in entries {
            let entry = entry?;
            let path = dir.join(entry.file_name());
            if entry.file_type()?.is_dir() {
                pending.push(path);
            } else if entry.file_name() == name {
                found.push(path);
            }
        }
    }
    Ok(found)
}

/// The project-local `.burin` path for `project_root`. Does not touch disk.
#[must_use]
pub fn project_burin_dir(project_root: impl AsRef<Path>) -> PathBuf {
    project_root.as_ref().join(".burin")
}

/// Create `<project_root>/.burin` and make it self-ignoring and owner-only.
///
/// Idempotent and cheap enough for hot paths: the marker is only written when
/// absent or when Burin's own generated body has changed.
pub fn ensure_project_burin_dir(project_root: impl AsRef<Path>) -> io::Result<PathBuf> {
    ensure_project_burin_subdir(project_root, "")
}

/// Create `<project_root>/.burin/<relative>` and make the owning `.burin`
/// self-ignoring and owner-only. An empty `relative` is equivalent to
/// [`ensure_project_burin_dir`].
///
/// Every directory created under `.burin/` is restricted, not just the leaf: an
/// intermediate left at `0755` would expose the private leaf beneath it to a
/// directory listing.
///
/// The project may be reached through a link. `.burin` and the folders in it may
/// not be links: a checkout can carry one, and Burin's records would land
/// wherever it leads.
pub fn ensure_project_burin_subdir(
    project_root: impl AsRef<Path>,
    relative: impl AsRef<Path>,
) -> io::Result<PathBuf> {
    let (project_root, relative) = (project_root.as_ref(), relative.as_ref());
    fs::create_dir_all(project_root)?;
    let real_root = fs::canonicalize(project_root)?;
    burin_tui_durable_file::create_private_dirs_nofollow(
        &real_root,
        &Path::new(".burin").join(relative),
    )
    .map_err(|error| match linked_folder(project_root, relative) {
        Some(link) => io::Error::new(
            error.kind(),
            localized_format!(
                "{} is a link; replace it with a real folder",
                link.display()
            ),
        ),
        None => error,
    })?;
    ensure_marker(&project_burin_dir(&real_root));
    let mut target = project_burin_dir(project_root);
    // Joining "" would leave a trailing separator.
    target.extend(relative);
    Ok(target)
}

/// The first of `.burin` and the folders of `relative` in it that is a link,
/// which [`ensure_project_burin_subdir`] refuses.
#[must_use]
pub fn linked_folder(
    project_root: impl AsRef<Path>,
    relative: impl AsRef<Path>,
) -> Option<PathBuf> {
    let mut folder = project_burin_dir(project_root);
    let is_link = |folder: &Path| {
        fs::symlink_metadata(folder).is_ok_and(|metadata| metadata.file_type().is_symlink())
    };
    if is_link(&folder) {
        return Some(folder);
    }
    for name in relative.as_ref() {
        folder.push(name);
        if is_link(&folder) {
            return Some(folder);
        }
    }
    None
}

/// The files in `.burin` that a session adds to.
const ADDED_TO: &[&str] = &[
    "usage.ndjson",
    "input-history.ndjson",
    "followups.ndjson",
    "lane-receipts.ndjson",
];

/// What to tell a person once when a folder Burin keeps its records in is a
/// link, and what that means for them. Checkpoints belong to the repository, so
/// its top folder counts too. So does a file there that a session adds to.
/// Shared context may be linked; Burin only reads it.
#[must_use]
pub fn linked_records_notice(project_root: impl AsRef<Path>) -> Option<String> {
    let project_root = project_root.as_ref();
    let all = linked_folder(project_root, "");
    let checkpoints = crate::git_checkpoint::linked_store(project_root);
    let mut links: Vec<PathBuf> = match &all {
        Some(link) => vec![link.clone()],
        None => artifacts()
            .iter()
            .filter(|rule| {
                rule.kind == ArtifactKind::Directory
                    && rule.tracking != ArtifactTracking::SharedContext
            })
            .filter_map(|rule| linked_folder(project_root, &rule.path))
            .collect(),
    };
    let same = |a: &Path, b: &Path| match (a.parent(), b.parent()) {
        (Some(x), Some(y)) => {
            a.file_name() == b.file_name() && fs::canonicalize(x).ok() == fs::canonicalize(y).ok()
        }
        _ => a == b,
    };
    links.extend(checkpoints.clone());
    let mut named: Vec<PathBuf> = Vec::new();
    for link in links {
        if !named.iter().any(|known| same(known, &link)) {
            named.push(link);
        }
    }
    let folders = named.len();
    if all.is_none() {
        let files = ADDED_TO
            .iter()
            .filter_map(|name| linked_folder(project_root, name));
        named.extend(files);
    }
    if named.is_empty() {
        return None;
    }
    let names: Vec<String> = named
        .iter()
        .map(|link| link.display().to_string())
        .collect();
    let mut notice = match names.as_slice() {
        [one] => format!("{one} is a link, and Burin does not write its records through links."),
        several => format!(
            "These are links, and Burin does not write its records through links: {}.",
            several.join(", ")
        ),
    };
    if all.is_some() {
        notice.push_str(" Usage and feedback are not saved.");
    }
    if checkpoints.is_some() {
        notice.push_str(" The assistant's changes can't be undone from a checkpoint.");
    }
    if linked_folder(project_root, "agents").is_some() {
        notice.push_str(" Other sessions can't reach this one.");
    }
    if names.len() > folders {
        notice.push_str(" What it would add to a linked file is not saved.");
    }
    notice.push_str(match (names.len(), folders) {
        (1, 1) => " Replace the link with a real folder.",
        (1, _) => " Replace the link with a real file.",
        (_, 0) => " Replace each link with a real file.",
        (several, folders) if several == folders => " Replace each link with a real folder.",
        _ => " Replace each link with a real folder or file.",
    });
    Some(notice)
}

/// First line of the generated marker; also the ownership sentinel.
#[must_use]
pub fn marker_header() -> &'static str {
    catalog().marker.header.as_str()
}

/// Write the marker unless a human owns the file. Best-effort by design: the
/// caller asked for a directory, and failing to annotate it must never break
/// the product. A caller that cannot write into the directory it just created
/// will fail loudly on its own write. A marker that is a link is left alone.
fn ensure_marker(burin_dir: &Path) {
    let path = burin_dir.join(".gitignore");
    let Ok(marker) = burin_tui_durable_file::Replace::new(&path).prepare_nofollow() else {
        return;
    };
    let desired = gitignore_contents();
    let stale = match marker.read() {
        // A hand-written ignore file is the user's decision; leave it.
        Ok(existing) => {
            existing != desired.as_bytes() && existing.starts_with(marker_header().as_bytes())
        }
        Err(error) => error.is_not_found(),
    };
    if stale {
        let _ = marker.bytes(desired.as_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ensure_creates_dir_and_marker() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = ensure_project_burin_dir(temp.path()).expect("ensure");
        assert_eq!(dir, temp.path().join(".burin"));
        let marker = fs::read_to_string(dir.join(".gitignore")).expect("marker");
        assert!(marker.starts_with(marker_header()));
        assert!(marker.contains("\n*\n"));
        assert!(marker.contains("!mcp.json"));
        assert!(marker.contains("!skills/**"));
    }

    #[test]
    fn subdir_marks_the_owning_burin_dir() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = ensure_project_burin_subdir(temp.path(), "conversations").expect("ensure");
        assert!(dir.is_dir());
        assert!(temp.path().join(".burin/.gitignore").is_file());
    }

    #[test]
    fn empty_relative_is_the_burin_root() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = ensure_project_burin_subdir(temp.path(), "").expect("ensure");
        assert_eq!(dir, temp.path().join(".burin"));
    }

    #[test]
    fn repeated_calls_are_idempotent() {
        let temp = tempfile::tempdir().expect("tempdir");
        ensure_project_burin_dir(temp.path()).expect("first");
        ensure_project_burin_dir(temp.path()).expect("second");
        assert_eq!(
            fs::read_to_string(temp.path().join(".burin/.gitignore")).expect("marker"),
            gitignore_contents()
        );
    }

    #[test]
    fn hand_written_marker_is_never_clobbered() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = ensure_project_burin_dir(temp.path()).expect("ensure");
        fs::write(dir.join(".gitignore"), "# mine\nconversations/\n").expect("hand edit");
        ensure_project_burin_dir(temp.path()).expect("re-ensure");
        assert_eq!(
            fs::read_to_string(dir.join(".gitignore")).expect("marker"),
            "# mine\nconversations/\n"
        );
    }

    #[test]
    fn stale_generated_marker_is_refreshed() {
        let temp = tempfile::tempdir().expect("tempdir");
        let dir = ensure_project_burin_dir(temp.path()).expect("ensure");
        fs::write(dir.join(".gitignore"), format!("{}\n*\n", marker_header())).expect("stale");
        ensure_project_burin_dir(temp.path()).expect("re-ensure");
        assert_eq!(
            fs::read_to_string(dir.join(".gitignore")).expect("marker"),
            gitignore_contents()
        );
    }

    #[test]
    fn nested_local_state_is_carved_out_of_shared_dirs() {
        assert!(nested_under_shared_dir("personas/state/"));
        assert!(!nested_under_shared_dir("conversations/"));
        let body = gitignore_contents();
        // `!personas/**` would otherwise re-include the runtime state.
        let personas_all = body.find("!personas/**").expect("personas re-included");
        let state = body.find("\npersonas/state/").expect("state carved out");
        assert!(state > personas_all, "carve-out must come after re-include");
    }

    #[test]
    fn home_config_names_are_not_in_the_shared_catalog() {
        // `~/.burin` never gets this marker; these names exist only there and
        // must not imply a project-local shared artifact.
        for name in ["config.json", "flags.json", "session.token", "admin.token"] {
            assert!(
                !rules_tracked_as(ArtifactTracking::SharedContext).any(|rule| rule.path == name),
                "{name} is a home-scope file"
            );
        }
    }

    /// The catalog is a checked-in data file with two readers, so its shape is
    /// worth pinning here rather than discovering at a user's first session.
    #[test]
    fn catalog_parses_and_is_well_formed() {
        let rules = artifacts();
        assert!(rules.len() > 30, "catalog looks truncated: {}", rules.len());

        let mut paths: Vec<&str> = rules.iter().map(|rule| rule.path.as_str()).collect();
        paths.sort_unstable();
        let before = paths.len();
        paths.dedup();
        assert_eq!(before, paths.len(), "a path is classified twice");

        for rule in rules {
            assert!(!rule.path.is_empty(), "empty path");
            assert!(
                !rule.path.starts_with('/') && !rule.path.starts_with(".burin"),
                "{} must be relative to `.burin/`",
                rule.path
            );
            assert!(
                !rule.path.ends_with('/'),
                "{} encodes its kind in a trailing slash; use `kind`",
                rule.path
            );
            assert_eq!(
                rule.path.contains('*'),
                rule.kind == ArtifactKind::Pattern,
                "{} and its kind disagree about being a glob",
                rule.path
            );
            assert!(
                !rule.description.is_empty(),
                "{} has no description",
                rule.path
            );
        }
    }
}
