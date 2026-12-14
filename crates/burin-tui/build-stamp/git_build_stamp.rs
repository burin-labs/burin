use std::collections::BTreeSet;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::Command;

/// The one owner of which repository paths the compiler consumes. `dirty` and
/// the rebuild watches are scoped to its answer rather than to a second list.
pub const BUILD_INPUTS_SCRIPT: &str = "scripts/ci/trial-resume-build-identity.sh";

pub struct GitBuildStamp {
    pub sha: String,
    pub dirty: String,
    pub commit_unix: String,
    /// The pathspec `dirty` was computed over. Empty means the whole
    /// repository: the compiled-input set could not be resolved, so every
    /// tracked change counts. That fallback can only over-report dirt.
    pub scope: Vec<OsString>,
}

pub fn capture(repo_root: &Path) -> GitBuildStamp {
    let sha = git_output(repo_root, &["rev-parse", "--verify", "HEAD^{commit}"])
        .unwrap_or_else(|| "nogit".to_string());
    let scope = match compiled_input_paths(repo_root, &sha) {
        Ok(paths) => paths,
        Err(reason) => {
            println!("cargo:warning=build stamp counts every tracked change as dirty: {reason}");
            Vec::new()
        }
    };
    let mut status: Vec<OsString> = ["status", "--porcelain", "--untracked-files=no", "--"]
        .into_iter()
        .map(OsString::from)
        .collect();
    status.extend(scope.iter().cloned());
    let dirty = match git_output_allow_empty(repo_root, &status) {
        Some(status) if !status.trim().is_empty() => "1".to_string(),
        _ => "0".to_string(),
    };
    let commit_unix = git_output(repo_root, &["show", "-s", "--format=%ct", "HEAD"])
        .unwrap_or_else(|| "unknown".to_string());

    GitBuildStamp {
        sha,
        dirty,
        commit_unix,
        scope,
    }
}

/// Repository-relative paths whose content the compiler reads, resolved by
/// [`BUILD_INPUTS_SCRIPT`] at `commit`. A file outside them cannot change the
/// executable, so an uncommitted edit there must not mark it dirty.
fn compiled_input_paths(repo_root: &Path, commit: &str) -> Result<Vec<OsString>, String> {
    if commit.len() != 40 {
        return Err(format!("no commit to resolve inputs at ({commit})"));
    }
    let script = repo_root.join(BUILD_INPUTS_SCRIPT);
    let output = Command::new("bash")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .current_dir(repo_root)
        .arg(&script)
        .args(["--input-paths", "--commit", commit])
        .output()
        .map_err(|error| format!("could not run {}: {error}", script.display()))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "{} exited {}: {}",
            BUILD_INPUTS_SCRIPT,
            output.status,
            stderr.trim()
        ));
    }
    let paths: Vec<OsString> = output
        .stdout
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
        .filter_map(git_path_from_bytes)
        .map(PathBuf::into_os_string)
        .collect();
    if paths.is_empty() {
        return Err(format!("{BUILD_INPUTS_SCRIPT} resolved no input paths"));
    }
    Ok(paths)
}

/// The HEAD revision of a checkout that has no uncommitted or untracked
/// change.
///
/// Cleanliness is the whole point: a source-linked build's identity is the
/// commit it was built from, and a dirty tree means the commit no longer
/// describes what was compiled. Refusing here is what keeps an attested
/// revision honest.
pub fn exact_clean_revision(repo_root: &Path) -> Result<String, String> {
    let status = git_output_allow_empty(
        repo_root,
        &["status", "--porcelain", "--untracked-files=all"],
    )
    .ok_or_else(|| format!("could not inspect Git status at {}", repo_root.display()))?;
    if !status.trim().is_empty() {
        return Err(format!(
            "source checkout is dirty at {}",
            repo_root.display()
        ));
    }
    let revision = git_output(repo_root, &["rev-parse", "--verify", "HEAD^{commit}"])
        .ok_or_else(|| format!("could not read Git revision at {}", repo_root.display()))?;
    if revision.len() != 40 || !revision.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(format!(
            "source checkout has an invalid Git revision: {revision}"
        ));
    }
    Ok(revision)
}

/// Rerun the stamp when HEAD, the index, or a tracked file inside `scope`
/// changes. An empty `scope` watches every tracked file, matching the
/// whole-repository `dirty` fallback.
pub fn emit_repository_watches(repo_root: &Path, scope: &[OsString]) {
    emit_tracked_file_watches(repo_root, scope);
    emit_watch_path(&repo_root.join(BUILD_INPUTS_SCRIPT));

    // Both are per-worktree. Git appends to `logs/HEAD` whenever the
    // checked-out branch moves, so it covers commits on a branch whose ref is
    // packed. Every rerun relinks `burin` (minutes under thin LTO), so files
    // that churn without moving HEAD are NOT watched:
    // - `packed-refs` lives in the directory every worktree of a clone
    //   shares; any other worktree's fetch or branch delete rewrites it.
    // - `index` is rewritten by any `git status` that refreshes stat data,
    //   including the eval harness's own pre-build check. Staging a file
    //   changes no compiled content until a watched source references it,
    //   and the commit that records it moves `logs/HEAD`.
    for path in ["HEAD", "logs/HEAD"] {
        if let Some(resolved) = git_path_output(repo_root, &["rev-parse", "--git-path", path]) {
            let absolute = if resolved.is_absolute() {
                resolved
            } else {
                repo_root.join(resolved)
            };
            emit_watch_path(&absolute);
        }
    }
}

fn emit_tracked_file_watches(repo_root: &Path, scope: &[OsString]) {
    let mut args: Vec<OsString> = ["ls-files", "-z", "--"]
        .into_iter()
        .map(OsString::from)
        .collect();
    args.extend(scope.iter().cloned());
    let Ok(output) = git_command(repo_root, &args).output() else {
        return;
    };
    if !output.status.success() {
        return;
    }

    let mut watches = BTreeSet::new();
    for relative in output
        .stdout
        .split(|byte| *byte == 0)
        .filter(|relative| !relative.is_empty())
        .filter_map(git_path_from_bytes)
    {
        let tracked_path = repo_root.join(relative);
        if let Some(watch) = existing_watch_path(&tracked_path) {
            watches.insert(watch);
        }
    }

    for path in watches {
        println!("cargo:rerun-if-changed={}", path.display());
    }
}

// Cargo continuously reruns a build script for a missing watched path. A
// parent directory instead quiesces after deletion and changes on restoration.
fn existing_watch_path(path: &Path) -> Option<PathBuf> {
    let existing = path
        .ancestors()
        .find(|candidate| candidate.symlink_metadata().is_ok())?;
    if existing.is_dir() {
        Some(existing.join("."))
    } else {
        Some(existing.to_path_buf())
    }
}

pub fn emit_watch_path(path: &Path) {
    if let Some(watch) = existing_watch_path(path) {
        println!("cargo:rerun-if-changed={}", watch.display());
    }
}

fn git_path_from_bytes(bytes: &[u8]) -> Option<PathBuf> {
    #[cfg(unix)]
    {
        use std::{ffi::OsString, os::unix::ffi::OsStringExt};

        Some(OsString::from_vec(bytes.to_vec()).into())
    }
    #[cfg(not(unix))]
    {
        String::from_utf8(bytes.to_vec()).ok().map(PathBuf::from)
    }
}

fn git_output<S: AsRef<OsStr>>(repo_root: &Path, args: &[S]) -> Option<String> {
    let text = git_output_allow_empty(repo_root, args)?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// `git_output`, but an empty stdout is a real answer rather than a failure.
/// `git status --porcelain` returns empty exactly when the tree is clean.
fn git_output_allow_empty<S: AsRef<OsStr>>(repo_root: &Path, args: &[S]) -> Option<String> {
    let output = git_command(repo_root, args).output().ok()?;
    if !output.status.success() {
        return None;
    }
    String::from_utf8(output.stdout).ok()
}

fn git_path_output<S: AsRef<OsStr>>(repo_root: &Path, args: &[S]) -> Option<PathBuf> {
    let output = git_command(repo_root, args).output().ok()?;
    if !output.status.success() {
        return None;
    }
    let mut path = output.stdout;
    if path.ends_with(b"\n") {
        path.pop();
        if path.ends_with(b"\r") {
            path.pop();
        }
    }
    if path.is_empty() {
        None
    } else {
        git_path_from_bytes(&path)
    }
}

fn git_command<S: AsRef<OsStr>>(repo_root: &Path, args: &[S]) -> Command {
    let mut command = Command::new("git");
    command
        .env("GIT_OPTIONAL_LOCKS", "0")
        .current_dir(repo_root)
        .args(args);
    command
}
