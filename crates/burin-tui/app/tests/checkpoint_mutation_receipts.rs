//! Source-effect evidence through the real headless checkpoint command.

use std::fs;
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Command;

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

mod common;

fn invoke(root: &Path, args: &[&str], expected: i32, env: &[(&str, String)]) -> Value {
    let (output, exit) = common::run_headless_with_env(root, args, None, env);
    assert_eq!(exit, expected, "{output}");
    serde_json::from_str(&output).expect("checkpoint JSON")
}

fn fixture() -> tempfile::TempDir {
    let temp = tempfile::tempdir().unwrap();
    common::init_seed_repo(temp.path());
    fs::write(temp.path().join(".git/info/exclude"), ".burin-user/\n").unwrap();
    temp
}

fn create(root: &Path) -> String {
    invoke(root, &["--print-json", "checkpoint", "create"], 0, &[])["checkpoint"]["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn preview(root: &Path, id: &str) -> Value {
    invoke(root, &["--print-json", "checkpoint", "revert", id], 0, &[])
}

fn restore(root: &Path, id: &str, tree: &str, expected: i32, env: &[(&str, String)]) -> Value {
    invoke(
        root,
        &[
            "--print-json",
            "checkpoint",
            "revert",
            id,
            "--confirm",
            "--expect-tree",
            tree,
        ],
        expected,
        env,
    )
}

fn receipts(root: &Path) -> Vec<Value> {
    fs::read_to_string(root.join(".burin/receipts/mutations.ndjson"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

fn file_state(bytes: &[u8], permissions: &fs::Permissions) -> Value {
    json!({"state": "file", "bytes": bytes.len(),
        "digest": format!("sha256:{}", hex::encode(Sha256::digest(bytes))),
        "permissions": common::file_permissions(permissions)})
}

fn artifact<'a>(receipt: &'a Value, root: &Path, relative: &str) -> &'a Value {
    let path = root.canonicalize().unwrap().join(relative);
    receipt["artifacts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["path"] == json!(path))
        .expect("source artifact was reached")
}

fn assert_safety_observation(receipt: &Value, root: &Path, safety_id: &str) {
    let safety = burin_tui_util::git_checkpoint::load_checkpoint(root, safety_id).unwrap();
    let path = safety.metadata_path;
    let relative = path.strip_prefix(root.canonicalize().unwrap()).unwrap();
    let entry = artifact(receipt, root, relative.to_str().unwrap());
    assert_eq!(entry["mode"], "delegated");
    assert_eq!(entry["before"]["state"], "unobserved");
    assert_eq!(
        entry["after"],
        file_state(
            &fs::read(&path).unwrap(),
            &fs::metadata(path).unwrap().permissions()
        )
    );
    assert!(entry.get("changed").is_none());
}

fn assert_inventory_unchanged(
    root: &Path,
    before: &std::collections::BTreeMap<PathBuf, common::FileSnapshot>,
    allow_preview_cache: bool,
) {
    let after = common::file_inventory(root);
    let changed: std::collections::BTreeSet<_> = before
        .keys()
        .chain(after.keys())
        .filter(|path| before.get(*path) != after.get(*path))
        .collect();
    if allow_preview_cache {
        // Computing the preview's tree materializes content-addressed objects
        // in the private Git store. No source, index, ref, metadata, or receipt
        // is allowed to change, and no existing cache object may be rewritten.
        for path in &changed {
            assert!(
                path.starts_with(".burin/checkpoints/store.git/objects"),
                "preview changed durable state at {}",
                path.display()
            );
            assert!(
                !before.contains_key(*path),
                "preview rewrote an existing cache object"
            );
        }
    } else {
        assert!(changed.is_empty(), "changed paths: {changed:?}");
    }
}

#[test]
fn preview_and_refusals_leave_the_whole_fixture_unchanged() {
    let _git = burin_tui_util::test_env::isolated_git();
    let temp = fixture();
    let root = temp.path();
    let id = create(root);
    fs::write(root.join("src/foo.txt"), b"changed\n").unwrap();
    let before = common::file_inventory(root);
    assert!(
        before.contains_key(Path::new("src/foo.txt")),
        "positive inventory control"
    );
    preview(root, &id);
    assert_inventory_unchanged(root, &before, true);
    let before = common::file_inventory(root);
    preview(root, &id);
    assert_inventory_unchanged(root, &before, false);
    restore(root, &id, "stale", 1, &[]);
    assert_inventory_unchanged(root, &before, false);
    let denied = invoke(
        root,
        &[
            "--print-json",
            "--workspace-as-data",
            "checkpoint",
            "revert",
            &id,
            "--confirm",
            "--expect-tree",
            "stale",
        ],
        1,
        &[],
    );
    assert!(denied["error"].as_str().unwrap().contains("data only"));
    assert_inventory_unchanged(root, &before, false);
}

#[test]
fn restore_attests_overwrite_and_deletion_once_and_retains_redo() {
    let _git = burin_tui_util::test_env::isolated_git();
    let temp = fixture();
    let root = temp.path();
    let id = create(root);
    fs::write(root.join("src/foo.txt"), b"changed\n").unwrap();
    fs::write(root.join("added.txt"), b"added\n").unwrap();
    let plan = preview(root, &id);
    assert_eq!(plan["restore_paths"], json!(["src/foo.txt"]));
    assert_eq!(plan["delete_paths"], json!(["added.txt"]));
    let before_rows = receipts(root).len();
    let source_permissions = fs::metadata(root.join("src/foo.txt"))
        .unwrap()
        .permissions();
    let added_permissions = fs::metadata(root.join("added.txt")).unwrap().permissions();
    let result = restore(root, &id, plan["observed_tree"].as_str().unwrap(), 0, &[]);
    assert_eq!(result["status"], "restored");
    assert_eq!(fs::read(root.join("src/foo.txt")).unwrap(), b"ORIGINAL\n");
    assert!(!root.join("added.txt").exists());
    let rows = receipts(root);
    assert_eq!(rows.len(), before_rows + 1, "one owner, one receipt");
    let receipt = rows.last().unwrap();
    assert_eq!(receipt["schema"], burin_tui_util::mutation_receipt::SCHEMA);
    assert_eq!(receipt["mode"], "mixed");
    assert_eq!(receipt["outcome"], "ok");
    assert_eq!(receipt["artifacts"].as_array().unwrap().len(), 3);
    let overwritten = artifact(receipt, root, "src/foo.txt");
    assert_eq!(
        overwritten["before"],
        file_state(b"changed\n", &source_permissions)
    );
    assert_eq!(
        overwritten["after"],
        file_state(
            b"ORIGINAL\n",
            &fs::metadata(root.join("src/foo.txt"))
                .unwrap()
                .permissions()
        )
    );
    let deleted = artifact(receipt, root, "added.txt");
    assert_eq!(
        deleted["before"],
        file_state(b"added\n", &added_permissions)
    );
    assert_eq!(deleted["after"], json!({"state": "absent"}));
    for entry in [overwritten, deleted] {
        assert_eq!(entry["mode"], "attested");
        assert_eq!(entry["changed"], true);
    }
    let safety = result["safety_checkpoint_id"].as_str().unwrap();
    assert_safety_observation(receipt, root, safety);
    let redo = preview(root, safety);
    restore(
        root,
        safety,
        redo["observed_tree"].as_str().unwrap(),
        0,
        &[],
    );
    assert_eq!(fs::read(root.join("src/foo.txt")).unwrap(), b"changed\n");
    assert_eq!(fs::read(root.join("added.txt")).unwrap(), b"added\n");
}

#[test]
fn matching_source_tree_records_only_the_real_safety_artifact() {
    let _git = burin_tui_util::test_env::isolated_git();
    let temp = fixture();
    let root = temp.path();
    let id = create(root);
    let plan = preview(root, &id);
    assert_eq!(plan["restore_paths"], json!([]));
    assert_eq!(plan["delete_paths"], json!([]));
    let result = restore(root, &id, plan["observed_tree"].as_str().unwrap(), 0, &[]);
    let rows = receipts(root);
    let receipt = rows.last().unwrap();
    assert_eq!(receipt["outcome"], "ok");
    assert_eq!(receipt["artifacts"].as_array().unwrap().len(), 1);
    assert_safety_observation(
        receipt,
        root,
        result["safety_checkpoint_id"].as_str().unwrap(),
    );
    assert_eq!(fs::read(root.join("src/foo.txt")).unwrap(), b"ORIGINAL\n");
}

#[cfg(unix)]
#[test]
fn mode_only_restore_and_redo_attest_the_real_executable_bit_change() {
    use std::os::unix::fs::PermissionsExt;

    let _git = burin_tui_util::test_env::isolated_git();
    let temp = fixture();
    let root = temp.path();
    let source = root.join("src/foo.txt");
    fs::set_permissions(&source, fs::Permissions::from_mode(0o644)).unwrap();
    let bytes = fs::read(&source).unwrap();
    let id = create(root);
    fs::set_permissions(&source, fs::Permissions::from_mode(0o755)).unwrap();
    let plan = preview(root, &id);
    assert_eq!(plan["restore_paths"], json!(["src/foo.txt"]));
    assert_eq!(plan["delete_paths"], json!([]));
    let before_rows = receipts(root).len();

    let result = restore(root, &id, plan["observed_tree"].as_str().unwrap(), 0, &[]);

    assert_eq!(result["status"], "restored");
    let restored_mode = fs::metadata(&source).unwrap().permissions().mode() & 0o7777;
    assert_eq!(restored_mode & 0o100, 0);
    assert_eq!(
        fs::read(&source).unwrap(),
        bytes,
        "the source effect is permissions only"
    );
    let rows = receipts(root);
    assert_eq!(rows.len(), before_rows + 1);
    let restored = artifact(rows.last().unwrap(), root, "src/foo.txt");
    assert_eq!(restored["mode"], "attested");
    assert_eq!(
        restored["changed"], true,
        "a supported mode change must never attest unchanged"
    );
    assert_eq!(restored["before"]["digest"], restored["after"]["digest"]);
    assert_eq!(restored["before"]["permissions"]["unix_mode"], 0o755);
    assert_eq!(restored["after"]["permissions"]["unix_mode"], restored_mode);

    let safety = result["safety_checkpoint_id"].as_str().unwrap();
    let redo = preview(root, safety);
    restore(
        root,
        safety,
        redo["observed_tree"].as_str().unwrap(),
        0,
        &[],
    );
    let redone_mode = fs::metadata(&source).unwrap().permissions().mode() & 0o7777;
    assert_eq!(redone_mode & 0o100, 0o100);
    assert_eq!(fs::read(&source).unwrap(), bytes);
    let rows = receipts(root);
    let redone = artifact(rows.last().unwrap(), root, "src/foo.txt");
    assert_eq!(redone["changed"], true);
    assert_eq!(redone["before"]["permissions"]["unix_mode"], restored_mode);
    assert_eq!(redone["after"]["permissions"]["unix_mode"], redone_mode);
}

#[cfg(unix)]
#[test]
fn partial_git_failure_records_changed_and_untouched_planned_sources() {
    use std::os::unix::fs::PermissionsExt;
    let _git = burin_tui_util::test_env::isolated_git();
    let temp = fixture();
    let root = temp.path();
    let id = create(root);
    fs::write(root.join("src/foo.txt"), b"changed\n").unwrap();
    fs::write(root.join("added.txt"), b"not deleted\n").unwrap();
    let plan = preview(root, &id);
    let wrappers = tempfile::tempdir().unwrap();
    let git = Command::new("which").arg("git").output().unwrap();
    assert!(git.status.success());
    let real_git = String::from_utf8(git.stdout).unwrap().trim().to_owned();
    let wrapper = wrappers.path().join("git");
    // The real restore fires before its enclosing process reports failure.
    // Other Git commands run normally; no product-only failure flag exists.
    fs::write(&wrapper, format!("#!/bin/sh\n'{}' \"$@\"\nstatus=$?\nfor arg do\n  if [ \"$arg\" = restore ] && [ \"$status\" = 0 ]; then\n    echo synthetic-after-restore >&2\n    exit 73\n  fi\ndone\nexit \"$status\"\n", real_git.replace('\'', "'\\''"))).unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    let path = std::env::join_paths(
        std::iter::once(wrappers.path().to_path_buf())
            .chain(std::env::split_paths(&std::env::var_os("PATH").unwrap())),
    )
    .unwrap();
    let source_permissions = fs::metadata(root.join("src/foo.txt"))
        .unwrap()
        .permissions();
    let added_permissions = fs::metadata(root.join("added.txt")).unwrap().permissions();
    let result = restore(
        root,
        &id,
        plan["observed_tree"].as_str().unwrap(),
        1,
        &[("PATH", path.to_string_lossy().into_owned())],
    );
    assert!(result["error"]
        .as_str()
        .unwrap()
        .contains("synthetic-after-restore"));
    assert_eq!(fs::read(root.join("src/foo.txt")).unwrap(), b"ORIGINAL\n");
    assert_eq!(fs::read(root.join("added.txt")).unwrap(), b"not deleted\n");
    let rows = receipts(root);
    let receipt = rows.last().unwrap();
    assert_eq!(receipt["outcome"], "error");
    assert_eq!(receipt["artifacts"].as_array().unwrap().len(), 3);
    let changed = artifact(receipt, root, "src/foo.txt");
    assert_eq!(
        changed["before"],
        file_state(b"changed\n", &source_permissions)
    );
    assert_eq!(
        changed["after"],
        file_state(
            b"ORIGINAL\n",
            &fs::metadata(root.join("src/foo.txt"))
                .unwrap()
                .permissions()
        )
    );
    assert_eq!(changed["changed"], true);
    let untouched = artifact(receipt, root, "added.txt");
    assert_eq!(
        untouched["before"],
        file_state(b"not deleted\n", &added_permissions)
    );
    assert_eq!(
        untouched["after"],
        file_state(b"not deleted\n", &added_permissions)
    );
    assert_eq!(untouched["changed"], false);
    let metadata = receipt["artifacts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["mode"] == "delegated")
        .unwrap();
    let metadata_path = PathBuf::from(metadata["path"].as_str().unwrap());
    assert_eq!(
        metadata["after"],
        file_state(
            &fs::read(&metadata_path).unwrap(),
            &fs::metadata(&metadata_path).unwrap().permissions()
        )
    );
    let safety: Value = serde_json::from_slice(&fs::read(metadata_path).unwrap()).unwrap();
    let safety_id = safety["id"].as_str().unwrap();
    assert!(result["error"].as_str().unwrap().contains(safety_id));
    let redo = preview(root, safety_id);
    restore(
        root,
        safety_id,
        redo["observed_tree"].as_str().unwrap(),
        0,
        &[],
    );
    assert_eq!(fs::read(root.join("src/foo.txt")).unwrap(), b"changed\n");
}
