//! Where a finished worker's work lands: its commits kept on the worker
//! branch, and that branch merged into the project's checked-out branch.

use std::sync::{Arc, PoisonError};

use serde_json::{json, Value};

use super::{git, outcome, reap, PoolInner, Worker};

/// Merge finished workers' branches into their repository's checked-out
/// branch, in the order the workers started: `ids` when given, otherwise
/// every finished worker with commits on its branch. A branch that
/// conflicts is not merged: the merge is aborted, its conflicting files
/// are reported, and the next branch is tried, so one conflict never
/// leaves the tree half-merged or hides the branches after it.
pub(super) fn merge(pool: &PoolInner, args: &Value) -> Result<Value, String> {
    let wanted: Option<Vec<String>> = args.get("ids").and_then(Value::as_array).map(|ids| {
        ids.iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect()
    });
    let mut workers: Vec<Arc<Worker>> = {
        let state = pool.state.lock().expect("worker pool poisoned");
        state.workers.values().cloned().collect()
    };
    workers.sort_by_key(|worker| worker.started);
    let mut merged = Vec::new();
    let mut already = Vec::new();
    let mut conflicted = Vec::new();
    let mut skipped = Vec::new();
    for worker in workers {
        reap(pool, &worker);
        if let Some(ids) = &wanted {
            if !ids.contains(&worker.id) {
                continue;
            }
        }
        let finished = worker
            .finished
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let Some(result) = finished else {
            skipped.push(json!({"id": worker.id, "reason": "still running"}));
            continue;
        };
        if result.diff.as_ref().map_or(0, |diff| diff.commits) == 0 {
            skipped.push(json!({"id": worker.id, "reason": "no commits on its branch"}));
            continue;
        }
        if branch_merged(&worker) {
            already.push(json!({"id": worker.id, "branch": worker.branch}));
            continue;
        }
        match merge_branch(&worker) {
            Ok(()) => {
                merged.push(json!({"id": worker.id, "branch": worker.branch, "goal": worker.goal}))
            }
            Err(MergeRefusal::Conflict(files)) => conflicted.push(json!({
                "id": worker.id,
                "branch": worker.branch,
                "goal": worker.goal,
                "files": files,
            })),
            Err(MergeRefusal::Other(reason)) => {
                skipped.push(json!({"id": worker.id, "reason": reason}));
            }
        }
    }
    Ok(json!({
        "merged": merged,
        "already_merged": already,
        "conflicted": conflicted,
        "skipped": skipped,
    }))
}

/// Whether the checked-out branch of the worker's repository holds every
/// commit on the worker branch. A branch with no commits of its own has
/// nothing to merge and reads as not merged.
pub(super) fn branch_merged(worker: &Worker) -> bool {
    let reference = format!("refs/heads/{}", worker.branch);
    let Ok(tip) = git(&worker.repo, &["rev-parse", "--verify", &reference]) else {
        return false;
    };
    tip != worker.base_sha
        && git(&worker.repo, &["merge-base", "--is-ancestor", &tip, "HEAD"]).is_ok()
}

enum MergeRefusal {
    Conflict(Vec<String>),
    Other(String),
}

/// Merge one worker branch into its repository's checked-out branch. A
/// checkout with uncommitted changes is refused before anything is touched;
/// a conflicting merge is aborted and names the conflicting files.
fn merge_branch(worker: &Worker) -> Result<(), MergeRefusal> {
    let repo = &worker.repo;
    let dirty = git(repo, &["status", "--porcelain", "--untracked-files=no"])
        .map_err(MergeRefusal::Other)?;
    if !dirty.is_empty() {
        return Err(MergeRefusal::Other(
            "the project checkout has uncommitted changes; commit or set them aside first".into(),
        ));
    }
    let message = match &worker.goal {
        Some(goal) => format!("Merge worker {} ({goal})", worker.id),
        None => format!("Merge worker {}", worker.id),
    };
    let reference = format!("refs/heads/{}", worker.branch);
    if git(
        repo,
        &["merge", "--no-ff", "--no-edit", "-m", &message, &reference],
    )
    .is_ok()
    {
        return Ok(());
    }
    let files = git(repo, &["diff", "--name-only", "--diff-filter=U"])
        .map(|list| list.lines().map(str::to_string).collect::<Vec<_>>())
        .unwrap_or_default();
    let _ = git(repo, &["merge", "--abort"]);
    if files.is_empty() {
        return Err(MergeRefusal::Other(format!(
            "merging {} failed",
            worker.branch
        )));
    }
    Err(MergeRefusal::Conflict(files))
}

/// Where a finished worker's commits are, measured from its worktree's HEAD
/// whatever branch or detached state it is in.
///
/// A worker that committed on a branch of its own (a project's contributor
/// guide often asks for one) or on a detached HEAD left its commits off
/// `burin-worker/<id>`, the branch the result names and every merge reads.
/// When HEAD builds on that branch, the branch moves to HEAD. A HEAD that
/// does not (the worker reset or rebased onto something else) is stranded:
/// the branch is left alone and the result says so, rather than reading the
/// same as work that landed.
pub(super) fn keep_work_on_worker_branch(worker: &Worker) -> outcome::Landing {
    let dir = &worker.worktree;
    let Ok(head) = git(dir, &["rev-parse", "--verify", "HEAD"]) else {
        return outcome::Landing::stranded("", "the worktree has no readable HEAD");
    };
    let reference = format!("refs/heads/{}", worker.branch);
    let Ok(tip) = git(dir, &["rev-parse", "--verify", &reference]) else {
        return outcome::Landing::stranded(&head, "the worker branch is gone");
    };
    if head == tip {
        return outcome::Landing::default();
    }
    if git(dir, &["merge-base", "--is-ancestor", &tip, &head]).is_err() {
        let reason = if git(
            dir,
            &["merge-base", "--is-ancestor", &worker.base_sha, &head],
        )
        .is_err()
        {
            "HEAD does not descend from the start commit"
        } else {
            "HEAD does not build on the worker branch"
        };
        return outcome::Landing::stranded(&head, reason);
    }
    if let Err(error) = git(dir, &["update-ref", &reference, &head, &tip]) {
        return outcome::Landing::stranded(
            &head,
            &format!("moving the worker branch failed: {error}"),
        );
    }
    outcome::Landing {
        committed_on: Some(git(dir, &["symbolic-ref", "--short", "-q", "HEAD"]).unwrap_or(head)),
        stranded: None,
    }
}
