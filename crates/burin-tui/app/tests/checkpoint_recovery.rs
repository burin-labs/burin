//! Exercise preview-bound recovery through the actual headless command tree.

use std::fs;
use std::path::Path;
use std::process::Command;

use serde_json::{json, Value};

mod common;
use common::file_inventory as inventory;

fn checkpoint(root: &Path, args: &[&str], expected_exit: i32) -> Value {
    let (output, exit) = common::run_headless(root, args, None);
    assert_eq!(exit, expected_exit, "{output}");
    serde_json::from_str(&output).expect("structured checkpoint result")
}

fn git_identity(root: &Path, args: &[&str]) -> Vec<u8> {
    let output = Command::new("git")
        .current_dir(root)
        .args(args)
        .output()
        .expect("run git");
    assert!(output.status.success());
    output.stdout
}

fn checkpoint_contains_current_bytes(root: &Path, path: &str) -> bool {
    let hash = String::from_utf8(git_identity(root, &["hash-object", "--", path])).unwrap();
    let output = Command::new("git")
        .current_dir(root)
        .arg(format!(
            "--git-dir={}",
            root.join(".burin/checkpoints/store.git").display()
        ))
        .args(["cat-file", "-e", hash.trim()])
        .output()
        .unwrap();
    output.status.success()
}

#[test]
fn listing_normal_expired_legacy_and_orphan_checkpoints_changes_no_state() {
    let _git = burin_tui_util::test_env::isolated_git();
    for mode in ["normal", "expired", "legacy", "orphan"] {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path();
        common::init_seed_repo(root);
        let created = checkpoint(root, &["--print-json", "checkpoint", "create"], 0);
        let path =
            std::path::PathBuf::from(created["checkpoint"]["metadata_path"].as_str().unwrap());
        let mut metadata: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        if mode == "expired" {
            metadata["created_at_epoch_ms"] = json!(0);
        } else if mode == "legacy" {
            metadata["storage"] = json!("user_repository");
            metadata["checkpoint_commit"] = metadata["base_head"].clone();
            git_identity(
                root,
                &[
                    "update-ref",
                    metadata["ref_name"].as_str().unwrap(),
                    metadata["base_head"].as_str().unwrap(),
                ],
            );
        }
        fs::write(&path, serde_json::to_vec(&metadata).unwrap()).unwrap();
        if mode == "orphan" {
            fs::remove_file(&path).unwrap();
        }
        let before = inventory(root);
        let listed = checkpoint(root, &["--print-json", "checkpoint", "list"], 0);
        assert_eq!(
            listed["checkpoints"].as_array().unwrap().len(),
            usize::from(mode != "orphan")
        );
        assert_eq!(inventory(root), before, "listing mutated {mode} state");
    }
}

#[test]
fn restore_and_redo_preserve_live_runtime_state_and_git_identity() {
    let _git = burin_tui_util::test_env::isolated_git();
    for mode in ["default", "custom-ignore", "root-ignore", "tracked-runtime"] {
        verify_restore_and_redo(mode);
    }
}

fn verify_restore_and_redo(mode: &str) {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    common::init_seed_repo(root);
    // The fixture helper places its fake user home inside the repository;
    // production user settings live outside it. Keep those fixture-only files
    // out of the source tree when comparing against an older target commit.
    fs::write(root.join(".git/info/exclude"), ".burin-user/\n").unwrap();
    let source = root.join("src/foo.txt");
    let state = root.join(".harn");
    fs::create_dir_all(&state).unwrap();
    let database = state.join("session-store.sqlite");
    let projection = state.join("fleet-projections.toml");
    // Reproduce provider bootstrap writing before the agent driver prepares
    // the default state's ignore marker. This must not enter a checkpoint.
    fs::write(&database, "bootstrap state\n").unwrap();
    fs::write(&projection, "source contract\n").unwrap();
    assert!(!state.join(".gitignore").exists());
    let receipt_dir = root.join(".harn-runs");
    fs::create_dir_all(&receipt_dir).unwrap();
    let receipt = receipt_dir.join("agent-turn.json");
    fs::write(&receipt, "prior run receipt\n").unwrap();
    let product_state = root.join(".burin");
    fs::create_dir_all(product_state.join("receipts")).unwrap();
    let prior_mutation = product_state.join("receipts/prior.json");
    fs::write(&prior_mutation, "prior mutation receipt\n").unwrap();
    if mode == "root-ignore" {
        fs::write(root.join(".gitignore"), ".burin/\n.harn-runs/\n").unwrap();
    }
    if mode != "default" {
        fs::write(state.join(".gitignore"), "# caller policy\n*.temporary\n").unwrap();
        fs::write(
            receipt_dir.join(".gitignore"),
            "# caller policy\n*.temporary\n",
        )
        .unwrap();
        fs::write(
            product_state.join(".gitignore"),
            "# caller policy\n*.temporary\n",
        )
        .unwrap();
    }
    if mode == "tracked-runtime" {
        git_identity(root, &["add", "--", ".burin", ".harn", ".harn-runs"]);
        git_identity(root, &["commit", "-m", "Previously tracked runtime"]);
    }
    let head = git_identity(root, &["rev-parse", "HEAD"]);
    let created = checkpoint(root, &["--print-json", "checkpoint", "create"], 0);
    let id = created["checkpoint"]["id"].as_str().unwrap();
    if mode == "tracked-runtime" {
        // Simulate an older target tree that contains live product state.
        let path =
            std::path::PathBuf::from(created["checkpoint"]["metadata_path"].as_str().unwrap());
        let mut metadata: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        metadata["checkpoint_commit"] = metadata["base_head"].clone();
        let store = format!(
            "--git-dir={}",
            root.join(".burin/checkpoints/store.git").display()
        );
        git_identity(
            root,
            &[
                &store,
                "update-ref",
                metadata["ref_name"].as_str().unwrap(),
                metadata["base_head"].as_str().unwrap(),
            ],
        );
        fs::write(path, serde_json::to_vec(&metadata).unwrap()).unwrap();
    }
    assert!(checkpoint_contains_current_bytes(root, "src/foo.txt"));
    if mode != "tracked-runtime" {
        assert!(!checkpoint_contains_current_bytes(
            root,
            ".harn/session-store.sqlite"
        ));
        assert!(!checkpoint_contains_current_bytes(
            root,
            ".harn-runs/agent-turn.json"
        ));
    }
    fs::write(&source, "STAGED SOURCE\n").unwrap();
    git_identity(root, &["add", "--", "src/foo.txt"]);
    let index = git_identity(root, &["write-tree"]);
    assert_ne!(index, git_identity(root, &["rev-parse", "HEAD^{tree}"]));
    // Source-linked Harn seals its durable receipt after the code checkpoint.
    fs::write(&receipt, "sealed run receipt\n").unwrap();
    fs::write(&source, "AGENT EDIT\n").unwrap();
    fs::write(&projection, "updated source contract\n").unwrap();
    fs::write(&database, "active session\n").unwrap();
    fs::write(&prior_mutation, "active mutation receipt\n").unwrap();
    let preview = checkpoint(root, &["--print-json", "checkpoint", "revert", id], 0);
    assert_eq!(preview["status"], "preview");
    assert_eq!(
        preview["restore_paths"],
        json!([".harn/fleet-projections.toml", "src/foo.txt"])
    );
    assert_eq!(preview["delete_paths"], json!([]));
    assert_eq!(fs::read_to_string(&source).unwrap(), "AGENT EDIT\n");
    let refused = checkpoint(
        root,
        &[
            "--print-json",
            "checkpoint",
            "revert",
            id,
            "--confirm",
            "--expect-tree",
            "stale",
        ],
        1,
    );
    assert!(refused["error"].as_str().unwrap().contains("changed since"));
    assert_eq!(fs::read_to_string(&source).unwrap(), "AGENT EDIT\n");
    let restored = checkpoint(
        root,
        &[
            "--print-json",
            "checkpoint",
            "revert",
            id,
            "--confirm",
            "--expect-tree",
            preview["observed_tree"].as_str().unwrap(),
        ],
        0,
    );
    assert_eq!(restored["status"], "restored");
    assert_eq!(fs::read_to_string(&source).unwrap(), "ORIGINAL\n");
    assert_eq!(
        fs::read_to_string(&projection).unwrap(),
        "source contract\n"
    );
    assert_eq!(fs::read_to_string(&database).unwrap(), "active session\n");
    assert_eq!(
        fs::read_to_string(&receipt).unwrap(),
        "sealed run receipt\n"
    );
    fs::write(&database, "session progressed after undo\n").unwrap();
    let safety = restored["safety_checkpoint_id"].as_str().unwrap();
    let redo_preview = checkpoint(root, &["--print-json", "checkpoint", "revert", safety], 0);
    checkpoint(
        root,
        &[
            "--print-json",
            "checkpoint",
            "revert",
            safety,
            "--confirm",
            "--expect-tree",
            redo_preview["observed_tree"].as_str().unwrap(),
        ],
        0,
    );
    assert_eq!(fs::read_to_string(&source).unwrap(), "AGENT EDIT\n");
    assert_eq!(
        fs::read_to_string(&projection).unwrap(),
        "updated source contract\n"
    );
    assert_eq!(
        fs::read_to_string(&database).unwrap(),
        "session progressed after undo\n"
    );
    assert_eq!(git_identity(root, &["rev-parse", "HEAD"]), head);
    assert_eq!(
        fs::read_to_string(&receipt).unwrap(),
        "sealed run receipt\n"
    );
    assert_eq!(git_identity(root, &["write-tree"]), index);
    assert_eq!(
        fs::read_to_string(&prior_mutation).unwrap(),
        "active mutation receipt\n"
    );
    assert!(checkpoint_contains_current_bytes(root, "src/foo.txt"));
    assert!(!checkpoint_contains_current_bytes(
        root,
        ".harn/session-store.sqlite"
    ));
    assert!(!checkpoint_contains_current_bytes(
        root,
        ".harn-runs/agent-turn.json"
    ));
    assert!(!checkpoint_contains_current_bytes(
        root,
        ".burin/receipts/prior.json"
    ));
    let actions = fs::read_to_string(product_state.join("receipts/mutations.ndjson"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap()["action"].clone())
        .collect::<Vec<_>>();
    assert_eq!(
        actions,
        vec![json!("create"), json!("revert"), json!("revert")]
    );
    let refused = checkpoint(
        root,
        &[
            "--print-json",
            "--workspace-as-data",
            "checkpoint",
            "create",
        ],
        1,
    );
    assert!(refused["error"].as_str().unwrap().contains("data only"));
}
