use super::*;

pub(super) fn git(root: &Path, args: &[&str]) {
    let status = std::process::Command::new("git")
        .current_dir(root)
        .args(args)
        .status()
        .expect("run git");
    assert!(status.success(), "git {args:?} failed");
}

/// Preview and immediately apply, for tests that are not exercising the
/// confirmation step itself.
pub(super) fn revert_now(root: &Path, checkpoint_id: &str) -> Result<GitCheckpointRestore, String> {
    let plan = plan_revert(root, checkpoint_id)?;
    apply_revert(&plan)
}

/// A throwaway repository plus the isolation that keeps it throwaway.
///
/// The guard is the load-bearing half. Almost every `git` these tests observe
/// is spawned by the checkpoint implementation itself, not by the fixture, so
/// isolating only the fixture's own commands would leave the code under test
/// reading the developer's configuration: a global `core.hooksPath` breaks the
/// LFS test and a global `filter.<name>` entry turns up in the content-filter
/// bypass. Isolating the process covers both callers with one owner, at the
/// cost of serializing these tests against every other environment test, which
/// is the correct trade for a suite whose alternative is measuring the machine.
pub(super) struct TestRepo {
    _git: crate::test_env::EnvGuard,
    dir: tempfile::TempDir,
}

impl TestRepo {
    pub(super) fn path(&self) -> &Path {
        self.dir.path()
    }
}

pub(super) fn init_repo() -> TestRepo {
    let _git = crate::test_env::isolated_git();
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q", "-b", "main"]);
    git(dir.path(), &["config", "user.email", "checkpoint@test"]);
    git(dir.path(), &["config", "user.name", "Checkpoint Test"]);
    git(dir.path(), &["config", "commit.gpgsign", "false"]);
    std::fs::write(dir.path().join("tracked.txt"), "base\n").unwrap();
    git(dir.path(), &["add", "."]);
    git(dir.path(), &["commit", "-q", "-m", "seed"]);
    crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    TestRepo { _git, dir }
}

#[test]
fn a_repository_without_a_commit_offers_no_checkpoint_instead_of_failing() {
    let _git = crate::test_env::isolated_git();
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q", "-b", "main"]);
    // A fresh `git init` must not refuse the user's first prompt.
    assert!(create_checkpoint(dir.path(), "tui-agent").is_err());
    assert!(!checkpoints_available(dir.path()));
    drop(_git);
    assert!(checkpoints_available(init_repo().path()));
}

#[test]
fn bug_regression_revert_round_trips_a_file_replaced_by_a_directory() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    std::fs::remove_file(dir.path().join("tracked.txt")).unwrap();
    std::fs::create_dir(dir.path().join("tracked.txt")).unwrap();
    std::fs::write(dir.path().join("tracked.txt/child"), "new content").unwrap();

    let restored = revert_now(dir.path(), &checkpoint.id).unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt")).unwrap(),
        "base\n"
    );
    revert_now(dir.path(), &restored.safety_checkpoint_id).unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt/child")).unwrap(),
        "new content"
    );
}

#[test]
fn bug_regression_checkpoint_keeps_newly_staged_files_even_when_they_are_ignored() {
    let dir = init_repo();
    std::fs::write(dir.path().join(".gitignore"), "important.txt\n").unwrap();
    std::fs::write(dir.path().join("important.txt"), "before the run").unwrap();
    git(dir.path(), &["add", "-f", "important.txt"]);
    let index_before = git_stdout(dir.path(), &["write-tree"], None).unwrap();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    std::fs::write(dir.path().join("important.txt"), "agent edit").unwrap();
    revert_now(dir.path(), &checkpoint.id).unwrap();

    assert_eq!(
        std::fs::read_to_string(dir.path().join("important.txt")).unwrap(),
        "before the run"
    );
    assert_eq!(
        git_stdout(dir.path(), &["write-tree"], None).unwrap(),
        index_before
    );
}

#[test]
fn revert_refuses_to_replace_a_directory_with_uncaptured_ignored_files() {
    let dir = init_repo();
    std::fs::write(dir.path().join(".gitignore"), "private.cache\n").unwrap();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    std::fs::remove_file(dir.path().join("tracked.txt")).unwrap();
    std::fs::create_dir(dir.path().join("tracked.txt")).unwrap();
    std::fs::write(dir.path().join("tracked.txt/child"), "new content").unwrap();
    std::fs::write(
        dir.path().join("tracked.txt/private.cache"),
        "uncaptured work",
    )
    .unwrap();

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();
    assert!(
        !plan
            .delete_paths
            .iter()
            .any(|path| path == "tracked.txt/private.cache"),
        "{plan:?}"
    );
    let result = apply_revert(&plan);
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt/private.cache")).unwrap(),
        "uncaptured work"
    );
    assert!(result.is_err());
}

#[test]
fn newly_staged_files_removed_before_capture_do_not_block_checkpoints() {
    let dir = init_repo();
    std::fs::write(dir.path().join("new.txt"), "staged then removed").unwrap();
    git(dir.path(), &["add", "new.txt"]);
    std::fs::remove_file(dir.path().join("new.txt")).unwrap();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    assert!(plan_revert(dir.path(), &checkpoint.id).unwrap().is_noop());
}

#[cfg(unix)]
#[test]
fn restore_never_removes_a_directory_through_an_ignored_parent_symlink() {
    let dir = init_repo();
    let outside = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("nested")).unwrap();
    std::fs::write(dir.path().join("nested/file.txt"), "saved source").unwrap();
    std::fs::write(dir.path().join(".gitignore"), "nested\n").unwrap();
    git(dir.path(), &["add", "-f", "nested/file.txt", ".gitignore"]);
    git(dir.path(), &["commit", "-q", "-m", "nested source"]);
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    std::fs::remove_file(dir.path().join("nested/file.txt")).unwrap();
    std::fs::remove_dir(dir.path().join("nested")).unwrap();
    std::fs::create_dir(outside.path().join("file.txt")).unwrap();
    std::os::unix::fs::symlink(outside.path(), dir.path().join("nested")).unwrap();

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();
    assert!(
        plan.restore_paths
            .iter()
            .any(|path| path == "nested/file.txt"),
        "{plan:?}"
    );
    let result = apply_revert(&plan);
    assert!(
        outside.path().join("file.txt").is_dir(),
        "restore removed an outside directory: {result:?}"
    );
    assert!(result.unwrap_err().contains("is a symbolic link"));
    assert!(std::fs::symlink_metadata(dir.path().join("nested"))
        .unwrap()
        .file_type()
        .is_symlink());
}

#[test]
fn checkpoint_restore_preserves_pre_run_dirty_state_without_moving_branch() {
    let dir = init_repo();
    std::fs::write(dir.path().join("tracked.txt"), "pre-run dirty\n").unwrap();
    std::fs::write(dir.path().join("untracked.txt"), "pre-run untracked\n").unwrap();

    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    let branch_before = git_stdout(dir.path(), &["rev-parse", "HEAD"], None).unwrap();
    assert_eq!(branch_before, checkpoint.base_head);

    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();
    std::fs::write(dir.path().join("agent.txt"), "agent file\n").unwrap();
    revert_now(dir.path(), &checkpoint.id).unwrap();

    let branch_after = git_stdout(dir.path(), &["rev-parse", "HEAD"], None).unwrap();
    assert_eq!(branch_after, checkpoint.base_head);
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt")).unwrap(),
        "pre-run dirty\n"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("untracked.txt")).unwrap(),
        "pre-run untracked\n"
    );
    assert!(!dir.path().join("agent.txt").exists());
    let status = git_stdout(dir.path(), &["status", "--short"], None).unwrap();
    assert!(status.contains("M tracked.txt"), "{status}");
    assert!(status.contains("?? untracked.txt"), "{status}");
}

/// The headline of #4285: a revert used to run `reset --hard` + `clean -fd`
/// over the whole repository, so untracked work a colleague (or the user in
/// another editor) wrote after the checkpoint was deleted with no way back.
/// Reverting is still allowed to remove it — that is what reverting means —
/// but the pre-revert checkpoint has to make it recoverable.
#[test]
fn revert_keeps_user_work_it_removes_recoverable_from_the_pre_revert_checkpoint() {
    let dir = init_repo();
    std::fs::write(dir.path().join("other.txt"), "committed\n").unwrap();
    git(dir.path(), &["add", "."]);
    git(dir.path(), &["commit", "-q", "-m", "other"]);

    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();

    // The agent edits one file; meanwhile the user writes work of their own.
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();
    std::fs::write(dir.path().join("other.txt"), "user edit in flight\n").unwrap();
    std::fs::write(dir.path().join("user-notes.md"), "USER WORK\n").unwrap();
    std::fs::create_dir_all(dir.path().join("scratch")).unwrap();
    std::fs::write(dir.path().join("scratch/plan.md"), "USER PLAN\n").unwrap();

    let restored = revert_now(dir.path(), &checkpoint.id).unwrap();

    // The revert did what it says: the tree matches the checkpoint again.
    assert!(!dir.path().join("user-notes.md").exists());
    assert!(!dir.path().join("scratch").exists());
    assert_eq!(
        std::fs::read_to_string(dir.path().join("other.txt")).unwrap(),
        "committed\n"
    );

    // And every byte it removed is one `/checkpoint revert` away.
    revert_now(dir.path(), &restored.safety_checkpoint_id).unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.path().join("user-notes.md")).unwrap(),
        "USER WORK\n"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("scratch/plan.md")).unwrap(),
        "USER PLAN\n"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("other.txt")).unwrap(),
        "user edit in flight\n"
    );
}

/// A revert may only touch what it declared. Files that already match the
/// checkpoint are outside the blast radius and are never opened.
#[test]
fn revert_plan_names_only_the_paths_that_differ() {
    let dir = init_repo();
    std::fs::write(dir.path().join("untouched.txt"), "same either way\n").unwrap();
    git(dir.path(), &["add", "."]);
    git(dir.path(), &["commit", "-q", "-m", "untouched"]);

    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();
    std::fs::write(dir.path().join("added.txt"), "agent addition\n").unwrap();

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();

    assert_eq!(plan.restore_paths, vec!["tracked.txt".to_string()]);
    assert_eq!(plan.delete_paths, vec!["added.txt".to_string()]);
    assert!(plan.head_moved_to.is_none());
    assert_eq!(plan.overwritten_path_count(), 2);
    assert!(
        !plan.restore_paths.iter().any(|p| p == "untouched.txt")
            && !plan.delete_paths.iter().any(|p| p == "untouched.txt"),
        "a file identical to the checkpoint must stay outside the blast radius: {plan:?}"
    );
}

/// Previewing is not doing. The unconfirmed path must leave the tree alone.
#[test]
fn revert_plan_changes_nothing_on_disk() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();
    std::fs::write(dir.path().join("user-notes.md"), "USER WORK\n").unwrap();

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();

    assert!(!plan.is_noop());
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt")).unwrap(),
        "agent edit\n"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("user-notes.md")).unwrap(),
        "USER WORK\n"
    );
}

/// `reset --hard <base>` moved the branch, so a revert silently threw away
/// commits made after the checkpoint. A revert restores file contents; it is
/// not a history operation.
#[test]
fn revert_leaves_commits_made_after_the_checkpoint_intact() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    std::fs::write(dir.path().join("shipped.txt"), "user commit\n").unwrap();
    git(dir.path(), &["add", "."]);
    git(dir.path(), &["commit", "-q", "-m", "user work"]);
    let advanced = git_stdout(dir.path(), &["rev-parse", "HEAD"], None).unwrap();

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();
    assert_eq!(plan.head_moved_to.as_deref(), Some(advanced.as_str()));
    apply_revert(&plan).unwrap();

    assert_eq!(
        git_stdout(dir.path(), &["rev-parse", "HEAD"], None).unwrap(),
        advanced,
        "revert must not move the branch off the user's commit"
    );
    assert_eq!(
        git_stdout(dir.path(), &["cat-file", "-p", "HEAD:shipped.txt"], None).unwrap(),
        "user commit",
        "the commit's content must survive in history"
    );
}

/// `clean -fd` reached `.burin/` whenever the generated ignore marker was
/// not present at the checkpoint's base commit, deleting the checkpoint
/// store mid-revert — the safety net erasing itself, and every other
/// checkpoint with it.
#[test]
fn revert_never_deletes_the_checkpoint_store() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    // Explicitly track the normally-local generated marker after the
    // checkpoint, so restoring the checkpoint's tree removes it again.
    git(dir.path(), &["add", "-f", ".burin/.gitignore"]);
    git(dir.path(), &["commit", "-q", "-m", "track burin marker"]);
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();

    let restored = revert_now(dir.path(), &checkpoint.id).unwrap();

    let store = checkpoint_store_path(dir.path());
    assert!(
        store.join("objects").is_dir(),
        "revert destroyed its own object store"
    );
    let listed = list_checkpoints(dir.path()).unwrap();
    assert!(
        listed
            .checkpoints
            .iter()
            .any(|entry| entry.id == checkpoint.id),
        "revert destroyed the checkpoint it restored from"
    );
    assert!(
        listed
            .checkpoints
            .iter()
            .any(|entry| entry.id == restored.safety_checkpoint_id),
        "revert destroyed the undo point it just created"
    );
}

/// A plan the user approved describes a tree that existed when they read
/// it. If the tree moved since, the declared blast radius is stale and the
/// revert must stop rather than destroy paths nobody was shown.
#[test]
fn revert_refuses_a_plan_whose_tree_moved_after_preview() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();
    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();

    std::fs::write(dir.path().join("arrived-later.md"), "NEW USER WORK\n").unwrap();
    let error = apply_revert(&plan).unwrap_err();

    assert!(
        error.contains("changed after this revert was previewed"),
        "unexpected error: {error}"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("arrived-later.md")).unwrap(),
        "NEW USER WORK\n",
        "a refused revert must not have touched anything"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt")).unwrap(),
        "agent edit\n"
    );
}

/// A gitlink is a pointer, not content. Deleting the directory it points at
/// would destroy an entire nested checkout, so a revert reports the pointer
/// and leaves it alone (#4286).
#[test]
fn revert_reports_changed_submodule_pointers_instead_of_deleting_them() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();

    let nested = dir.path().join("vendor");
    std::fs::create_dir_all(&nested).unwrap();
    git(&nested, &["init", "-q", "-b", "main"]);
    git(&nested, &["config", "user.email", "nested@test"]);
    git(&nested, &["config", "user.name", "Nested"]);
    git(&nested, &["config", "commit.gpgsign", "false"]);
    std::fs::write(nested.join("lib.txt"), "vendored source\n").unwrap();
    git(&nested, &["add", "."]);
    git(&nested, &["commit", "-q", "-m", "vendor"]);

    let plan = plan_revert(dir.path(), &checkpoint.id).unwrap();
    assert_eq!(plan.skipped_submodule_paths, vec!["vendor".to_string()]);
    assert!(
        !plan.delete_paths.iter().any(|path| path == "vendor"),
        "a submodule pointer must never enter the delete set: {plan:?}"
    );

    apply_revert(&plan).unwrap();

    assert_eq!(
        std::fs::read_to_string(nested.join("lib.txt")).unwrap(),
        "vendored source\n",
        "revert deleted a nested checkout it does not own"
    );
}

fn git_lfs_available() -> bool {
    std::process::Command::new("git")
        .args(["lfs", "version"])
        .output()
        .is_ok_and(|output| output.status.success())
}

/// The real product case for #4286. git-lfs stores a pointer in Git and the
/// bytes in the user's `.git/lfs/objects`. Burin's checkpoint refs live in
/// the isolated store, which LFS cannot see, so the user's own `git lfs
/// prune` is entitled to delete content that only a checkpoint references.
/// A revert through a smudge filter that cannot resolve the pointer does
/// not degrade to restoring a stub — Git removes the path outright, so the
/// revert destroys both the file and the copy it was rescuing it from.
#[test]
fn revert_restores_lfs_content_after_the_user_prunes_lfs_objects() {
    if !git_lfs_available() {
        // Loud, because a silent skip on the only test that covers this
        // class would read as coverage.
        eprintln!(
            "SKIPPED revert_restores_lfs_content_after_the_user_prunes_lfs_objects: \
             git-lfs is not installed. \
             revert_restores_content_behind_a_clean_filter covers the same class \
             without it."
        );
        return;
    }
    let dir = init_repo();
    git(dir.path(), &["lfs", "install", "--local"]);
    git(dir.path(), &["lfs", "track", "*.bin"]);
    git(dir.path(), &["add", ".gitattributes"]);
    git(dir.path(), &["commit", "-q", "-m", "track binaries"]);

    let asset = dir.path().join("asset.bin");
    let agent_content = b"agent-produced binary content\n";
    std::fs::write(&asset, agent_content).unwrap();

    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();

    git(dir.path(), &["lfs", "prune", "--force"]);
    std::fs::write(&asset, b"mangled\n").unwrap();

    revert_now(dir.path(), &checkpoint.id).unwrap();

    assert_eq!(
        std::fs::read(&asset).unwrap(),
        agent_content,
        "the revert did not bring back the bytes the checkpoint was taken of"
    );
}

/// The same class as the git-lfs case, reduced to its mechanism so it runs
/// without the git-lfs binary: any `clean` filter makes what Git stores
/// differ from what the working tree holds, and any `smudge` filter can
/// fail to reverse it. A checkpoint has to be immune to both.
#[cfg(unix)]
#[test]
fn revert_restores_content_behind_a_clean_filter() {
    let dir = init_repo();
    git(
        dir.path(),
        &[
            "config",
            "filter.stub.clean",
            "cat >/dev/null; printf 'POINTER-STUB\\n'",
        ],
    );
    // A smudge that cannot reproduce the content, exactly as git-lfs
    // behaves once the object it points at has been pruned.
    git(dir.path(), &["config", "filter.stub.smudge", "false"]);
    git(dir.path(), &["config", "filter.stub.required", "true"]);
    std::fs::write(dir.path().join(".gitattributes"), "*.bin filter=stub\n").unwrap();
    git(dir.path(), &["add", ".gitattributes"]);
    git(dir.path(), &["commit", "-q", "-m", "declare the filter"]);

    let asset = dir.path().join("asset.bin");
    let agent_content = b"agent-produced binary content\n";
    std::fs::write(&asset, agent_content).unwrap();

    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    std::fs::write(&asset, b"mangled\n").unwrap();

    revert_now(dir.path(), &checkpoint.id).unwrap();

    assert_eq!(
        std::fs::read(&asset).unwrap(),
        agent_content,
        "the checkpoint stored what the filter produced instead of what the file held"
    );
}

/// The bypass names only drivers that are actually configured, so a
/// repository keeps running the commands it ran before this existed except
/// where a filter would have rewritten its content.
///
/// The assertion is about an absent driver rather than an empty result:
/// Git resolves global config too, so a developer with git-lfs installed
/// legitimately sees `filter.lfs` here in a repository that does not use
/// it. That is harmless — an identity filter only reaches files whose
/// `.gitattributes` selects the driver — but it means emptiness is not the
/// property to assert.
#[test]
fn filter_bypass_ignores_drivers_that_are_not_configured() {
    let dir = init_repo();
    let args = content_filter_bypass_args(dir.path());
    assert!(
        !args.iter().any(|arg| arg.contains("filter.stub.")),
        "bypassed a driver nobody configured: {args:?}"
    );
}

/// Driver names may contain dots, and the same driver is normally declared
/// several times over (once per setting, and again in global config), so
/// the bypass trims from the right and emits each driver once.
#[test]
fn filter_bypass_names_each_driver_once() {
    let dir = init_repo();
    git(dir.path(), &["config", "filter.my.driver.clean", "cat"]);
    git(dir.path(), &["config", "filter.my.driver.smudge", "cat"]);
    git(dir.path(), &["config", "filter.my.driver.required", "true"]);

    let args = content_filter_bypass_args(dir.path());

    let named: Vec<&String> = args
        .iter()
        .filter(|arg| arg.starts_with("filter.my.driver."))
        .collect();
    assert_eq!(
        named,
        vec![
            "filter.my.driver.clean=cat",
            "filter.my.driver.smudge=cat",
            "filter.my.driver.process=",
            "filter.my.driver.required=false",
        ],
        "full argument list was {args:?}"
    );
    // Every assignment is introduced by its own `-c`.
    assert_eq!(
        args.iter().filter(|arg| *arg == "-c").count() * 2,
        args.len()
    );
}

#[test]
fn checkpoint_creation_does_not_modify_real_index() {
    let dir = init_repo();
    std::fs::write(dir.path().join("tracked.txt"), "dirty\n").unwrap();
    let before = git_stdout(dir.path(), &["diff", "--cached", "--name-only"], None).unwrap();
    create_checkpoint(dir.path(), "test").unwrap();
    let after = git_stdout(dir.path(), &["diff", "--cached", "--name-only"], None).unwrap();
    assert_eq!(before, after);
}

#[test]
fn checkpoint_creation_does_not_write_refs_to_user_repository() {
    let dir = init_repo();

    create_checkpoint(dir.path(), "test").unwrap();

    let refs = git_stdout(
        dir.path(),
        &["for-each-ref", "--format=%(refname)", "refs/burin"],
        None,
    )
    .unwrap();
    assert!(refs.is_empty(), "checkpoint leaked user refs: {refs}");
}

#[test]
fn checkpoint_creation_does_not_write_objects_to_user_repository() {
    let dir = init_repo();
    std::fs::write(dir.path().join("tracked.txt"), "dirty snapshot\n").unwrap();
    let before = git_stdout(dir.path(), &["count-objects", "-v"], None).unwrap();

    create_checkpoint(dir.path(), "test").unwrap();

    let after = git_stdout(dir.path(), &["count-objects", "-v"], None).unwrap();
    assert_eq!(after, before, "checkpoint leaked user Git objects");
}

#[test]
fn checkpoint_snapshot_honors_user_repository_excludes() {
    let dir = init_repo();
    std::fs::write(
        dir.path().join(".git").join("info").join("exclude"),
        "private.log\n",
    )
    .unwrap();
    std::fs::write(
        dir.path().join("private.log"),
        "not part of the workspace snapshot\n",
    )
    .unwrap();

    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    let tree_paths = checkpoint_object_stdout(
        &checkpoint,
        &[
            "ls-tree",
            "-r",
            "--name-only",
            &checkpoint.checkpoint_commit,
        ],
    )
    .unwrap();

    assert!(!tree_paths.lines().any(|path| path == "private.log"));
    assert!(
        !tree_paths
            .lines()
            .any(|path| path.starts_with(".burin/checkpoints/")),
        "checkpoint captured its own private store: {tree_paths}"
    );
}

#[test]
fn retention_drops_old_refs_metadata_and_isolated_objects() {
    let dir = init_repo();
    std::fs::write(dir.path().join("tracked.txt"), "first\n").unwrap();
    let mut first = create_checkpoint(dir.path(), "first").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "second\n").unwrap();
    let mut second = create_checkpoint(dir.path(), "second").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "third\n").unwrap();
    let mut third = create_checkpoint(dir.path(), "third").unwrap();
    first.created_at_epoch_ms = 1;
    second.created_at_epoch_ms = 2;
    third.created_at_epoch_ms = 3;
    persist_checkpoint_metadata(&first).unwrap();
    persist_checkpoint_metadata(&second).unwrap();
    persist_checkpoint_metadata(&third).unwrap();

    enforce_retention_at(dir.path(), 3, 2, u128::MAX).unwrap();

    assert!(!first.metadata_path.exists());
    assert!(second.metadata_path.exists());
    assert!(third.metadata_path.exists());
    let store = checkpoint_store_path(dir.path());
    assert!(checkpoint_git_stdout(
        dir.path(),
        &store,
        &["show-ref", "--verify", &first.ref_name],
        None,
    )
    .is_err());
    assert!(
        checkpoint_git_stdout(
            dir.path(),
            &store,
            &["cat-file", "-e", &first.checkpoint_commit],
            None,
        )
        .is_err(),
        "expired checkpoint object survived isolated-store GC"
    );
    assert_eq!(
        list_checkpoints_without_retention(dir.path())
            .unwrap()
            .checkpoints
            .len(),
        2
    );
}

#[cfg(unix)]
#[test]
fn retention_removes_nothing_behind_a_link() {
    let dir = init_repo();
    let mut expired = create_checkpoint(dir.path(), "expired").unwrap();
    expired.created_at_epoch_ms = 1;
    persist_checkpoint_metadata(&expired).unwrap();
    let other = dir.path().join("other");
    let checkpoints = dir.path().join(".burin/checkpoints");
    std::fs::rename(&checkpoints, &other).unwrap();
    std::os::unix::fs::symlink(&other, &checkpoints).unwrap();
    let inside = std::fs::canonicalize(dir.path()).unwrap();
    let target = std::fs::canonicalize(&expired.metadata_path).unwrap();
    assert!(target.starts_with(inside));

    enforce_retention_at(dir.path(), 101, CHECKPOINT_RETENTION_COUNT, 99).unwrap();

    assert!(target.exists());
}

#[test]
fn retention_expires_checkpoints_by_age_even_below_count_bound() {
    let dir = init_repo();
    let mut expired = create_checkpoint(dir.path(), "expired").unwrap();
    expired.created_at_epoch_ms = 1;
    persist_checkpoint_metadata(&expired).unwrap();

    enforce_retention_at(dir.path(), 101, CHECKPOINT_RETENTION_COUNT, 99).unwrap();

    assert!(!expired.metadata_path.exists());
    assert!(checkpoint_git_stdout(
        dir.path(),
        &checkpoint_store_path(dir.path()),
        &["cat-file", "-e", &expired.checkpoint_commit],
        None,
    )
    .is_err());
}

#[test]
fn retention_reaps_private_refs_that_lost_their_metadata() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "orphan").unwrap();
    std::fs::remove_file(&checkpoint.metadata_path).unwrap();

    enforce_retention(dir.path()).unwrap();
    let listed = list_checkpoints(dir.path()).unwrap();

    assert!(listed.checkpoints.is_empty());
    assert!(checkpoint_git_stdout(
        dir.path(),
        &checkpoint_store_path(dir.path()),
        &["cat-file", "-e", &checkpoint.checkpoint_commit],
        None,
    )
    .is_err());
}

/// Turning the safety net on by default means every prompt in every Git
/// workspace now writes a checkpoint, so the cost has to scale with what
/// the turn changed rather than with how big the repository is. Unchanged
/// objects are read back through alternates instead of being copied, so a
/// large repository with a one-line edit stores a one-line edit.
#[test]
fn checkpoint_cost_tracks_the_change_not_the_repository_size() {
    let dir = init_repo();
    for index in 0..400 {
        let module = dir.path().join(format!("module{:03}", index % 20));
        std::fs::create_dir_all(&module).unwrap();
        std::fs::write(
            module.join(format!("source{index:03}.txt")),
            "x".repeat(4 * 1_024),
        )
        .unwrap();
    }
    git(dir.path(), &["add", "."]);
    git(
        dir.path(),
        &["commit", "-q", "-m", "a repository with history"],
    );

    // One small edit, the shape of an ordinary turn.
    std::fs::write(dir.path().join("module000/source000.txt"), "one line\n").unwrap();
    std::fs::write(dir.path().join(".gitignore"), "module*/\n").unwrap();
    std::fs::write(dir.path().join("module000/ignored.txt"), "private\n").unwrap();
    let checkpoint = create_checkpoint(dir.path(), "tui-agent").unwrap();
    assert_eq!(
        checkpoint_object_stdout(
            &checkpoint,
            &[
                "show",
                &format!("{}:module000/source000.txt", checkpoint.checkpoint_commit)
            ]
        )
        .unwrap(),
        "one line"
    );
    assert!(checkpoint_object_stdout(
        &checkpoint,
        &[
            "cat-file",
            "-e",
            &format!("{}:module000/ignored.txt", checkpoint.checkpoint_commit)
        ]
    )
    .is_err());

    let listed = list_checkpoints_without_retention(dir.path()).unwrap();
    assert!(
        listed.disk_usage_bytes < 128 * 1_024,
        "a one-file turn in a ~1.6 MiB repository stored {}",
        format_disk_usage(listed.disk_usage_bytes)
    );
}

#[test]
fn realistic_multi_turn_session_stays_at_the_count_and_disk_bound() {
    let dir = init_repo();
    let user_objects_before = git_stdout(dir.path(), &["count-objects", "-v"], None).unwrap();
    for turn in 0..12 {
        let mut state = (turn as u64).wrapping_add(1);
        let mut content = vec![0_u8; 16 * 1_024];
        for byte in &mut content {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            *byte = state as u8;
        }
        std::fs::write(dir.path().join("tracked.txt"), content).unwrap();
        create_checkpoint(dir.path(), "multi-turn-measure").unwrap();
    }
    enforce_retention_at(dir.path(), epoch_millis(), 10, CHECKPOINT_RETENTION_AGE_MS).unwrap();

    let listed = list_checkpoints_without_retention(dir.path()).unwrap();
    let user_objects_after = git_stdout(dir.path(), &["count-objects", "-v"], None).unwrap();

    assert_eq!(listed.checkpoints.len(), 10);
    assert_eq!(user_objects_after, user_objects_before);
    assert!(
        listed.disk_usage_bytes < 2 * 1_024 * 1_024,
        "12 realistic turns used {} after retaining 10",
        format_disk_usage(listed.disk_usage_bytes)
    );
}

#[test]
fn legacy_user_ref_is_migrated_before_user_objects_are_pruned() {
    let dir = init_repo();
    let repo_root = git_repo_root(dir.path()).unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "legacy dirty\n").unwrap();
    let base_head = git_stdout(dir.path(), &["rev-parse", "HEAD"], None).unwrap();
    let id = "legacy";
    let index = TempIndex::new(id);
    git_stdout(dir.path(), &["read-tree", &base_head], Some(index.path())).unwrap();
    git_stdout(dir.path(), &["add", "-A", "--", "."], Some(index.path())).unwrap();
    let tree = git_stdout(dir.path(), &["write-tree"], Some(index.path())).unwrap();
    let commit = git_stdout_with_env(
        dir.path(),
        &[
            "commit-tree",
            &tree,
            "-p",
            &base_head,
            "-m",
            "legacy checkpoint",
        ],
        Some(index.path()),
        &[
            ("GIT_AUTHOR_NAME", "Burin Checkpoint"),
            ("GIT_AUTHOR_EMAIL", "checkpoint@burin.local"),
            ("GIT_COMMITTER_NAME", "Burin Checkpoint"),
            ("GIT_COMMITTER_EMAIL", "checkpoint@burin.local"),
        ],
    )
    .unwrap();
    let ref_name = checkpoint_ref_name(id);
    git_stdout(dir.path(), &["update-ref", &ref_name, &commit], None).unwrap();
    let legacy = GitCheckpoint {
        id: id.to_string(),
        repo_root: repo_root.clone(),
        base_head,
        checkpoint_commit: commit.clone(),
        ref_name,
        storage: CheckpointStorage::UserRepository,
        migration_pack: None,
        metadata_path: checkpoint_metadata_path(&repo_root, id),
        created_at_epoch_ms: epoch_millis(),
        source: "legacy-test".to_string(),
        dirty_status: " M tracked.txt".to_string(),
    };
    persist_checkpoint_metadata(&legacy).unwrap();
    load_checkpoint(dir.path(), id).unwrap();

    enforce_retention(dir.path()).unwrap();
    let listed = list_checkpoints(dir.path()).unwrap();
    let migrated = listed
        .checkpoints
        .iter()
        .find(|checkpoint| checkpoint.id == id)
        .unwrap_or_else(|| panic!("migrated checkpoint missing from {listed:?}"));
    assert_eq!(migrated.storage, CheckpointStorage::Isolated);
    assert!(git_stdout(
        dir.path(),
        &["show-ref", "--verify", &migrated.ref_name],
        None
    )
    .is_err());

    git_stdout(dir.path(), &["prune", "--expire=now"], None).unwrap();
    checkpoint_object_stdout(migrated, &["cat-file", "-e", &commit]).unwrap();
    let keep_path = checkpoint_store_path(&repo_root)
        .join("objects")
        .join("pack")
        .join(format!(
            "pack-{}.keep",
            migrated.migration_pack.as_deref().unwrap()
        ));
    assert!(std::fs::read_to_string(&keep_path)
        .unwrap()
        .contains("burin-checkpoint-migration"));

    std::fs::remove_file(&migrated.metadata_path).unwrap();
    enforce_retention(dir.path()).unwrap();
    assert!(checkpoint_git_stdout(
        dir.path(),
        &checkpoint_store_path(&repo_root),
        &["cat-file", "-e", &commit],
        None,
    )
    .is_err());
}

#[test]
fn checkpoint_listing_accounts_for_storage_bytes() {
    let dir = init_repo();
    create_checkpoint(dir.path(), "test").unwrap();

    let listed = list_checkpoints(dir.path()).unwrap();

    assert!(listed.disk_usage_bytes > 0);
    assert_ne!(format_disk_usage(listed.disk_usage_bytes), "0 B");
}

#[test]
fn status_listing_remains_available_outside_git_worktrees() {
    let dir = tempfile::tempdir().unwrap();

    let listed = list_checkpoints_if_git(dir.path()).unwrap();

    assert!(listed.is_none());
    assert!(!dir.path().join(".burin").exists());
}

#[test]
fn list_checkpoints_returns_newest_first_and_counts_invalid_metadata() {
    let dir = init_repo();
    let first = create_checkpoint(dir.path(), "first").unwrap();
    let second = create_checkpoint(dir.path(), "second").unwrap();
    let metadata_dir = dir.path().join(".burin").join("checkpoints");
    std::fs::write(metadata_dir.join("not-a-checkpoint.json"), "{").unwrap();

    let listed = list_checkpoints(dir.path()).unwrap();

    assert_eq!(listed.invalid_metadata_count, 1);
    let ids: Vec<&str> = listed
        .checkpoints
        .iter()
        .map(|checkpoint| checkpoint.id.as_str())
        .collect();
    assert_eq!(ids, vec![second.id.as_str(), first.id.as_str()]);
}

#[test]
fn checkpoint_commit_uses_builtin_identity() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();

    let author = checkpoint_object_stdout(
        &checkpoint,
        &[
            "show",
            "-s",
            "--format=%an <%ae>|%cn <%ce>",
            &checkpoint.checkpoint_commit,
        ],
    )
    .unwrap();

    assert_eq!(
        author,
        "Burin Checkpoint <checkpoint@burin.local>|Burin Checkpoint <checkpoint@burin.local>"
    );
}

#[test]
fn restore_rejects_metadata_commit_that_does_not_match_ref() {
    let dir = init_repo();
    let checkpoint = create_checkpoint(dir.path(), "test").unwrap();
    std::fs::write(dir.path().join("tracked.txt"), "agent edit\n").unwrap();

    let mut metadata: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&checkpoint.metadata_path).unwrap()).unwrap();
    metadata["checkpoint_commit"] = serde_json::Value::String(checkpoint.base_head.clone());
    std::fs::write(
        &checkpoint.metadata_path,
        serde_json::to_string_pretty(&metadata).unwrap(),
    )
    .unwrap();

    let error = plan_revert(dir.path(), &checkpoint.id).unwrap_err();

    assert!(
        error.contains("does not match Git ref"),
        "unexpected error: {error}"
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join("tracked.txt")).unwrap(),
        "agent edit\n"
    );
}
