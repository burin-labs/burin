//! One source snapshot selection policy for capture, preview, and safety undo.

use std::io::Write;
use std::path::Path;

use super::{checkpoint_snapshot_git_bytes, checkpoint_snapshot_git_stdout};

const RUNTIME_ROOTS: &[&str] = &[".burin", ".harn", ".harn-runs"];
const PROJECTION: &str = ".harn/fleet-projections.toml";

pub(super) fn is_runtime_path(path: &str) -> bool {
    is_runtime_path_bytes(path.as_bytes())
}

fn is_runtime_path_bytes(path: &[u8]) -> bool {
    path != PROJECTION.as_bytes()
        && RUNTIME_ROOTS.iter().any(|root| {
            path == root.as_bytes()
                || path
                    .strip_prefix(root.as_bytes())
                    .is_some_and(|rest| rest.starts_with(b"/"))
        })
}

/// Runtime state is not source, even when tracked or allowed by caller ignore
/// rules. Filter the private index, never the user's worktree or staged index.
pub(super) fn source_tree(
    repo_root: &Path,
    store: &Path,
    head: &str,
    index_env: Option<&Path>,
) -> Result<String, String> {
    let projection_exception = format!(":(exclude,literal){PROJECTION}");
    checkpoint_snapshot_git_stdout(repo_root, store, &["read-tree", head], index_env)?;
    let mut remove = vec![
        "rm",
        "--cached",
        "-r",
        "-f",
        "--quiet",
        "--ignore-unmatch",
        "--",
    ];
    remove.extend_from_slice(RUNTIME_ROOTS);
    remove.push(&projection_exception);
    checkpoint_snapshot_git_stdout(repo_root, store, &remove, index_env)?;
    // Retire deleted entries before naming paths to add. An old file path
    // can now name a directory, and `add -f` would capture its ignored files.
    checkpoint_snapshot_git_stdout(repo_root, store, &["add", "-u"], index_env)?;
    // Enumerate Git-visible paths and apply our source policy. Negative
    // `git add` pathspecs still fail when a root ignore rule
    // ignores the excluded directory. Literal NUL records also preserve unusual
    // filenames and avoid the command-line limit in large repositories.
    let mut visible = checkpoint_snapshot_git_bytes(
        repo_root,
        store,
        &[
            "ls-files",
            "--cached",
            "--others",
            "--exclude-standard",
            "-z",
        ],
        index_env,
    )?;
    // The private index starts at HEAD. Newly staged files may already be
    // tracked by the user's index even when ignore rules hide them from HEAD.
    visible.extend(checkpoint_snapshot_git_bytes(
        repo_root,
        store,
        &["ls-files", "--cached", "-z"],
        None,
    )?);
    let deleted = checkpoint_snapshot_git_bytes(
        repo_root,
        store,
        &["diff-files", "--name-only", "--diff-filter=D", "-z"],
        None,
    )?;
    let deleted: std::collections::BTreeSet<_> = deleted.split(|byte| *byte == 0).collect();
    let mut paths = tempfile::NamedTempFile::new()
        .map_err(|error| format!("could not prepare checkpoint source paths: {error}"))?;
    let mut count = 0;
    for path in visible
        .split(|byte| *byte == 0)
        .filter(|path| !path.is_empty())
        .collect::<std::collections::BTreeSet<_>>()
    {
        if is_runtime_path_bytes(path) || deleted.contains(path) {
            continue;
        }
        paths
            .write_all(b":(literal)")
            .and_then(|()| paths.write_all(path))
            .and_then(|()| paths.write_all(&[0]))
            .map_err(|error| format!("could not write checkpoint source paths: {error}"))?;
        count += 1;
    }
    if count > 0 {
        let pathspec = format!("--pathspec-from-file={}", paths.path().display());
        checkpoint_snapshot_git_stdout(
            repo_root,
            store,
            &["add", "-f", "-A", &pathspec, "--pathspec-file-nul"],
            index_env,
        )?;
    }
    checkpoint_snapshot_git_stdout(repo_root, store, &["write-tree"], index_env)
}
