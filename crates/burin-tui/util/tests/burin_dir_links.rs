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
use burin_tui_util::git_checkpoint::{checkpoints_available, create_checkpoint};
use burin_tui_util::input_history;
use burin_tui_util::test_env::isolated_git;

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
