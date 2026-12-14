//! Apply a locked revert plan after its safety checkpoint is durable.

use std::collections::BTreeSet;
use std::path::{Component, Path, PathBuf};

use super::{
    enforce_retention, user_git_with_checkpoint_objects_pathspec, GitCheckpoint,
    GitCheckpointRestore, RevertPlan,
};

pub(super) fn apply(
    current: RevertPlan,
    safety: &GitCheckpoint,
) -> Result<GitCheckpointRestore, String> {
    let repo_root = current.checkpoint.repo_root.clone();
    let checkpoint = current.checkpoint;

    let restores: BTreeSet<PathBuf> = current.restore_paths.iter().map(PathBuf::from).collect();
    let (blocking_deletes, later_deletes): (Vec<_>, Vec<_>) =
        current.delete_paths.iter().partition(|path| {
            let path = Path::new(path);
            path.ancestors().any(|parent| restores.contains(parent))
                || restores
                    .range(path.to_path_buf()..)
                    .next()
                    .is_some_and(|restore| restore.starts_with(path))
        });
    // File and directory replacements need their obstructions removed first.
    // Unrelated deletions still wait until Git has restored successfully.
    for path in blocking_deletes {
        delete_path(&repo_root, path)?;
    }
    if !current.restore_paths.is_empty() {
        for path in &current.restore_paths {
            let absolute = checked_path(&repo_root, path)?;
            if std::fs::symlink_metadata(&absolute).is_ok_and(|metadata| metadata.is_dir()) {
                // Git recursively removes obstructions, including ignored
                // files absent from the checkpoint. Only empty directories are safe.
                std::fs::remove_dir(&absolute).map_err(|error| {
                    format!("cannot restore {path}: its directory still contains uncaptured files or cannot be removed: {error}")
                })?;
            }
        }
        user_git_with_checkpoint_objects_pathspec(
            &checkpoint,
            &repo_root,
            &[
                "restore",
                "--source",
                &checkpoint.checkpoint_commit,
                "--worktree",
                "--pathspec-from-file=-",
                "--pathspec-file-nul",
            ],
            &current.restore_paths,
        )?;
    }
    for path in later_deletes {
        delete_path(&repo_root, path)?;
    }
    enforce_retention(&repo_root)?;

    Ok(GitCheckpointRestore {
        checkpoint,
        safety_checkpoint_id: safety.id.clone(),
        restored_paths: current.restore_paths,
        deleted_paths: current.delete_paths,
        skipped_submodule_paths: current.skipped_submodule_paths,
    })
}

fn delete_path(repo_root: &Path, path: &str) -> Result<(), String> {
    let absolute = checked_path(repo_root, path)?;
    match std::fs::remove_file(&absolute) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(format!("could not remove {}: {error}", absolute.display())),
    }
    prune_empty_parents(repo_root, path);
    Ok(())
}

fn checked_path(repo_root: &Path, path: &str) -> Result<PathBuf, String> {
    let relative = Path::new(path);
    if path.is_empty()
        || relative
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
    {
        return Err(format!(
            "refusing to change {path}: a revert only touches paths inside {}",
            repo_root.display()
        ));
    }
    let mut parent = repo_root.to_path_buf();
    for part in relative.parent().into_iter().flat_map(Path::components) {
        parent.push(part);
        match std::fs::symlink_metadata(&parent) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(format!(
                    "refusing to change {path}: parent {} is a symbolic link",
                    parent.display()
                ));
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => break,
            Err(error) => {
                return Err(format!(
                    "could not inspect parent {}: {error}",
                    parent.display()
                ))
            }
        }
    }
    Ok(repo_root.join(relative))
}

fn prune_empty_parents(repo_root: &Path, relative_path: &str) {
    let mut current = repo_root.join(relative_path);
    while let Some(parent) = current.parent() {
        if parent == repo_root || !parent.starts_with(repo_root) {
            return;
        }
        if std::fs::remove_dir(parent).is_err() {
            return;
        }
        current = parent.to_path_buf();
    }
}
