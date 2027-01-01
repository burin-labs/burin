//! A checkout can carry a link where Burin keeps its own records. Nothing may
//! be created or changed where such a link leads, and a session must
//! still be able to run.
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::Path;

use burin_tui_util::burin_dir::{
    ensure_project_burin_dir, ensure_project_burin_subdir, gitignore_contents,
    linked_records_notice,
};
use burin_tui_util::env_profile_commands::write_saved_profile;
use burin_tui_util::git_checkpoint::{checkpoints_available, create_checkpoint};
use burin_tui_util::input_history;
use burin_tui_util::mutation_receipt::{record_mutation, ArtifactPlan, MutationIntent};
use burin_tui_util::test_env::{isolated_git, EnvGuard};
use burin_tui_util::usage_store::{append_project_record, UsageRecord};
use burin_tui_util::worktree_lifecycle::{self, PlanMutation};
use burin_tui_util::worktree_sync_manifest;
use serde_json::json;

fn mode(path: &Path) -> u32 {
    fs::metadata(path).unwrap().permissions().mode() & 0o777
}

/// A project, and a folder next to it that holds one file.
fn project_and_other() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let (project, other) = (temp.path().join("project"), temp.path().join("other"));
    fs::create_dir(&project).unwrap();
    fs::create_dir(&other).unwrap();
    fs::set_permissions(&other, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(other.join("old.txt"), "").unwrap();
    (temp, project, other)
}

/// Make `link` lead to `target`, which must be inside the test's own folder.
fn link_to(temp: &tempfile::TempDir, target: &Path, link: &Path) {
    let parent = fs::canonicalize(target.parent().unwrap()).unwrap();
    assert!(parent.starts_with(fs::canonicalize(temp.path()).unwrap()));
    symlink(target, link).unwrap();
}

fn assert_untouched(other: &Path) {
    let names: Vec<_> = fs::read_dir(other)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(names, ["old.txt"]);
    assert_eq!(mode(other), 0o755);
}

#[test]
fn a_real_folder_gets_the_marker_also_when_the_project_is_opened_through_a_link() {
    let (temp, project, _) = project_and_other();
    let opened = temp.path().join("opened");
    symlink(&project, &opened).unwrap();

    let folder = ensure_project_burin_subdir(&opened, "personas/state").unwrap();

    assert_eq!(folder, opened.join(".burin/personas/state"));
    for private in [".burin", ".burin/personas", ".burin/personas/state"] {
        assert_eq!(mode(&project.join(private)), 0o700, "{private}");
    }
    assert_eq!(
        fs::read_to_string(project.join(".burin/.gitignore")).unwrap(),
        gitignore_contents()
    );
    assert_eq!(linked_records_notice(&opened), None);
}

#[test]
fn a_linked_burin_folder_is_refused_and_named() {
    let (temp, project, other) = project_and_other();
    link_to(&temp, &other, &project.join(".burin"));
    let root = project.to_string_lossy();

    for error in [
        ensure_project_burin_dir(&project).unwrap_err(),
        ensure_project_burin_subdir(&project, "tool-results").unwrap_err(),
    ] {
        let text = error.to_string();
        assert!(text.contains("project/.burin is a link"), "{text}");
    }
    input_history::append(&root, "a prompt", 10);
    let notice = linked_records_notice(&project).unwrap();
    assert!(
        notice.contains("Usage and feedback are not saved."),
        "{notice}"
    );
    assert!(
        notice.contains("Other sessions can't reach this one."),
        "{notice}"
    );
    assert_untouched(&other);
}

#[test]
fn a_linked_subfolder_is_refused() {
    let (temp, project, other) = project_and_other();
    ensure_project_burin_dir(&project).unwrap();
    link_to(&temp, &other, &project.join(".burin/checkpoints"));

    for relative in ["checkpoints", "checkpoints/store.git"] {
        let text = ensure_project_burin_subdir(&project, relative)
            .unwrap_err()
            .to_string();
        assert!(text.contains(".burin/checkpoints is a link"), "{text}");
    }
    let notice = linked_records_notice(&project).unwrap();
    assert!(!notice.contains("Usage"), "{notice}");
    assert!(!notice.contains("Other sessions"), "{notice}");
    assert_untouched(&other);
}

#[test]
fn a_linked_marker_is_left_alone() {
    let (temp, project, other) = project_and_other();
    fs::create_dir(project.join(".burin")).unwrap();
    let marker = project.join(".burin/.gitignore");
    link_to(&temp, &other.join("new.txt"), &marker);

    ensure_project_burin_subdir(&project, "tool-results").unwrap();

    assert!(fs::symlink_metadata(&marker).unwrap().is_symlink());
    assert_untouched(&other);
}

fn commit_repository(project: &Path) {
    for args in [
        &["init", "-q"][..],
        &[
            "-c",
            "user.name=a",
            "-c",
            "user.email=a@example.com",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "a",
        ],
    ] {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(project)
            .status()
            .unwrap();
        assert!(status.success());
    }
}

/// Checkpoints belong to the repository, so a session opened in a subfolder has
/// to hear about a link at the top.
#[test]
fn a_subfolder_hears_about_the_link_at_the_top_of_the_repository() {
    let _git = isolated_git();
    let (temp, project, other) = project_and_other();
    commit_repository(&project);
    let inner = project.join("inner");
    fs::create_dir(&inner).unwrap();
    assert_eq!(linked_records_notice(&inner), None);
    link_to(&temp, &other, &project.join(".burin"));

    let notice = linked_records_notice(&inner).unwrap();

    assert!(notice.contains("project/.burin is a link"), "{notice}");
    assert!(
        notice.contains("can't be undone from a checkpoint"),
        "{notice}"
    );
    assert!(!notice.contains("Usage"), "{notice}");
    assert!(!notice.contains("Other sessions"), "{notice}");
    let whole = linked_records_notice(&project).unwrap();
    assert_eq!(whole.matches("project/.burin").count(), 1, "{whole}");
    assert_untouched(&other);
}

/// The terminal withholds a prompt whose checkpoint failed, unless checkpoints
/// are not available here. A linked folder must count as the latter.
#[test]
fn a_linked_folder_makes_checkpoints_unavailable_not_failed() {
    let _git = isolated_git();
    let (temp, project, other) = project_and_other();
    commit_repository(&project);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
    assert!(checkpoints_available(&project), "the control must hold");
    link_to(&temp, &other, &project.join(".burin"));

    assert!(create_checkpoint(&project, "test").is_err());
    assert!(!checkpoints_available(&project));
    assert_untouched(&other);
}

/// Each of these files is added to or locked, so a link in its place would
/// lead the record, or an empty file, somewhere else.
#[test]
fn a_linked_file_is_not_written_through() {
    let _git = isolated_git();
    let (temp, project, other) = project_and_other();
    let root = project.to_string_lossy().into_owned();
    commit_repository(&project);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root);
    fs::create_dir_all(project.join(".burin/checkpoints")).unwrap();
    let target = other.join("existing");
    fs::write(&target, "keep\n").unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o644)).unwrap();
    for name in ["usage.ndjson", "input-history.ndjson"] {
        link_to(&temp, &target, &project.join(".burin").join(name));
    }
    let lock = project.join(".burin/checkpoints/.lifecycle.lock");
    link_to(&temp, &other.join("made"), &lock);

    input_history::append(&root, "a prompt", 10);
    let record: UsageRecord = serde_json::from_str(
        r#"{"schema_version":1,"recorded_at_ms":0,"session_id":"s","provider":"p","model":"m","known_cost_usd":0}"#,
    )
    .unwrap();
    let usage = append_project_record(&project, &record).unwrap_err();
    let checkpoint = create_checkpoint(&project, "before").unwrap_err();

    assert!(
        format!("{usage:#}").contains("usage.ndjson is a link"),
        "{usage:#}"
    );
    assert!(checkpoint.to_string().contains("is a link"), "{checkpoint}");
    assert_eq!(fs::read_to_string(&target).unwrap(), "keep\n");
    let mode = fs::metadata(&target).unwrap().permissions().mode();
    assert_eq!(
        mode & 0o777,
        0o644,
        "its permissions are not ours to change"
    );
    assert!(!other.join("made").exists());
    let notice = linked_records_notice(&project).unwrap();
    assert!(notice.contains("usage.ndjson"), "{notice}");
    assert!(notice.contains("input-history.ndjson"), "{notice}");
    assert!(notice.contains("with a real file."), "{notice}");
}

/// The person names the command, not where the file leads.
#[test]
fn a_command_does_not_write_its_file_through_a_link() {
    let (temp, project, other) = project_and_other();
    let target = other.join("existing");
    fs::write(&target, "keep\n").unwrap();
    fs::create_dir(project.join(".burin")).unwrap();
    let profile = project.join(".burin/environment-profile.json");
    for path in [
        &profile,
        &worktree_sync_manifest::manifest_path(&project),
        &worktree_lifecycle::plan_path(&project),
    ] {
        link_to(&temp, &target, path);
    }

    let manifest = worktree_sync_manifest::default_manifest(&project, &json!({}));
    let plan = worktree_lifecycle::default_plan(&project);
    for error in [
        write_saved_profile(&project, &json!({})).unwrap_err(),
        worktree_sync_manifest::write_manifest(&project, &manifest).unwrap_err(),
        worktree_lifecycle::write_plan(&project, &plan, PlanMutation::Refresh).unwrap_err(),
    ] {
        assert!(error.contains("is a link"), "{error}");
    }
    assert_eq!(fs::read_to_string(&target).unwrap(), "keep\n");

    // A shorter file replaces a longer one whole, and a team can read it.
    fs::remove_file(&profile).unwrap();
    fs::write(&profile, "x".repeat(500)).unwrap();
    fs::set_permissions(&profile, fs::Permissions::from_mode(0o644)).unwrap();
    write_saved_profile(&project, &json!({})).unwrap();
    assert_eq!(fs::read_to_string(&profile).unwrap(), "{}\n");
    assert_eq!(mode(&profile), 0o644);
}

/// Receipts for the person's own settings lie in their own Burin folder. A link
/// there is theirs; the same link in a project can come from somebody else.
#[test]
fn receipts_follow_a_link_only_in_the_persons_own_folder() {
    let (temp, project, other) = project_and_other();
    let home = temp.path().join("home/.burin");
    let guard = EnvGuard::new(&["HOME", "BURIN_HOME"]);
    guard.set("HOME", temp.path().join("home"));
    guard.set("BURIN_HOME", &home);
    let record = |folder: &Path| {
        let artifact = folder.join("settings.json");
        let target = other.join("receipts.ndjson");
        let _ = fs::remove_file(&target);
        fs::write(&target, "").unwrap();
        fs::create_dir_all(folder.join("receipts")).unwrap();
        link_to(&temp, &target, &folder.join("receipts/mutations.ndjson"));
        let intent = MutationIntent {
            subsystem: "test",
            action: "update",
            target_kind: "file",
            target_id: "settings.json",
            scope: "user",
        };
        let result = record_mutation(&project, intent, ArtifactPlan::Known(&[&artifact]), |_| {
            fs::write(&artifact, "{}").map_err(Into::into)
        });
        (
            result.map_err(|error| format!("{error:#}")),
            fs::read_to_string(&target).unwrap(),
        )
    };

    let (result, receipts) = record(&home);
    result.unwrap();
    assert!(receipts.contains("settings.json"), "{receipts}");

    let (result, receipts) = record(&project.join(".burin"));
    assert!(result.unwrap_err().contains("is a link"));
    assert_eq!(receipts, "");
}
