use super::*;
use std::process::Command;

fn git(root: &std::path::Path, args: &[&str]) {
    let output = Command::new("git")
        .current_dir(root)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn run(root: &str, action: CheckpointAction) -> Result<Value> {
    run_checkpoint(
        root,
        &CheckpointArgs { action },
        WorkspaceAuthority::Operator,
    )
}

fn preview(root: &str, id: &str) -> Value {
    run(
        root,
        CheckpointAction::Revert {
            id: id.to_string(),
            confirm: false,
            expect_tree: None,
        },
    )
    .unwrap()
}

fn restore(root: &str, preview: &Value) -> Result<Value> {
    run(
        root,
        CheckpointAction::Revert {
            id: preview["checkpoint_id"].as_str().unwrap().to_string(),
            confirm: true,
            expect_tree: preview["observed_tree"].as_str().map(str::to_owned),
        },
    )
}

#[test]
fn preview_restore_and_undo_refuse_stale_preview_and_preserve_index() {
    let root = tempfile::tempdir().unwrap();
    git(root.path(), &["init", "-q"]);
    let source = root.path().join("model.rs");
    std::fs::write(&source, "struct Before;\n").unwrap();
    git(root.path(), &["add", "model.rs"]);
    git(
        root.path(),
        &[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-qm",
            "fixture",
        ],
    );
    let project = root.path().to_str().unwrap();
    assert!(run(project, CheckpointAction::Create).is_err());
    burin_tui_util::workspace_trust::declare_trusted_for_run(project);
    let created = run(project, CheckpointAction::Create).unwrap();
    let id = created["checkpoint"]["id"].as_str().unwrap();
    std::fs::write(&source, "struct After;\n").unwrap();
    let first = preview(project, id);
    assert_eq!(first["restore_paths"], json!(["model.rs"]));
    assert_eq!(std::fs::read_to_string(&source).unwrap(), "struct After;\n");
    std::fs::write(&source, "struct Later;\n").unwrap();
    assert!(restore(project, &first).is_err());
    assert_eq!(std::fs::read_to_string(&source).unwrap(), "struct Later;\n");
    let restored = restore(project, &preview(project, id)).unwrap();
    assert_eq!(restored["restored_paths"], json!(["model.rs"]));
    assert_eq!(
        std::fs::read_to_string(&source).unwrap(),
        "struct Before;\n"
    );
    let undo_id = restored["safety_checkpoint_id"].as_str().unwrap();
    restore(project, &preview(project, undo_id)).unwrap();
    assert_eq!(std::fs::read_to_string(&source).unwrap(), "struct Later;\n");
    git(root.path(), &["diff", "--cached", "--exit-code"]);
    let listed = run(project, CheckpointAction::List).unwrap();
    assert!(listed["checkpoints"].as_array().unwrap().len() >= 3);
    assert!(run_checkpoint(
        project,
        &CheckpointArgs {
            action: CheckpointAction::Create
        },
        WorkspaceAuthority::DataOnly
    )
    .is_err());
}

#[test]
fn parser_requires_confirmation_and_preview_identity_together() {
    use crate::cli::Cli;
    use clap::Parser;
    for flags in [vec!["--confirm"], vec!["--expect-tree", "abc"]] {
        let mut argv = vec!["burin headless", "checkpoint", "revert", "checkpoint-id"];
        argv.extend(flags);
        assert!(Cli::try_parse_from(argv).is_err());
    }
}
