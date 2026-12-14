//! Revision-portable falsifier for #6472 slice 2 (lifecycle half).
//!
//! Uses only the public `worktree_lifecycle` API plus `fs`/`serde_json`, so it
//! compiles and runs unchanged on the pre-enrollment revision — where the
//! ledger simply never appears.

use std::fs;
use std::path::{Path, PathBuf};

use sha2::Digest as _;

use burin_tui_util::worktree_lifecycle::{load_or_create_default, plan_path};

fn ledger(root: &Path) -> PathBuf {
    root.join(".burin")
        .join("receipts")
        .join("mutations.ndjson")
}

fn lines(path: &Path) -> Vec<serde_json::Value> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    text.lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| serde_json::from_str(line).expect("receipt line is JSON"))
        .collect()
}

/// #6472: `env lifecycle refresh` destroyed a user-authored `setup_commands`
/// entry and wrote to neither ledger. This must become false.
#[test]
fn refresh_leaves_a_receipt_naming_what_it_replaced() {
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path();

    // Materialize, then author something the refresh will destroy.
    load_or_create_default(root).expect("materialize");
    let authored = "# Burin worktree lifecycle plan. Edit setup/teardown commands here.\n\
                    schema_version = 1\nenabled = true\nsetup_on_create = true\n\
                    teardown_on_remove = true\n\n[[setup_commands]]\nid = \"user-authored\"\n\
                    label = \"mine\"\nenabled = true\ncommand = \"./scripts/mine.sh\"\n\
                    working_directory = \".\"\ntimeout_seconds = 60\n\
                    [setup_commands.environment]\n\nteardown_commands = []\n";
    fs::write(plan_path(root), authored).expect("author plan");
    let _ = fs::remove_file(ledger(root));

    burin_tui_util::worktree_lifecycle::run_worktree_lifecycle_command_value(
        root,
        &["refresh".to_string(), "--force".to_string()],
    )
    .expect("forced refresh");

    let receipts = lines(&ledger(root));
    assert_eq!(receipts.len(), 1, "refresh left no receipt: {receipts:?}");
    assert_eq!(
        receipts[0]["subsystem"],
        serde_json::json!("worktree-lifecycle")
    );
    assert_eq!(receipts[0]["action"], serde_json::json!("plan.refresh"));
    let before_digest = receipts[0]["artifacts"][0]["before"]["digest"]
        .as_str()
        .expect("the receipt must digest what it replaced");
    let expected = format!(
        "sha256:{}",
        hex::encode(sha2::Sha256::digest(authored.as_bytes()))
    );
    assert_eq!(
        before_digest, expected,
        "digest does not match the destroyed plan"
    );
}

/// A nominally read-only load that finds an existing plan must record nothing.
#[test]
fn loading_an_existing_plan_records_nothing() {
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path();
    load_or_create_default(root).expect("materialize");
    let _ = fs::remove_file(ledger(root));
    load_or_create_default(root).expect("second load");
    assert!(lines(&ledger(root)).is_empty());
}
