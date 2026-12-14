//! Project-local `.burin/` session state must not be readable by other local
//! accounts (#5747).
//!
//! These tests drive the REAL writers — the same functions a live session
//! calls — and assert the mode of the file/directory that actually lands on
//! disk. They are not assertions about the helper in `private_state`; that
//! module has its own unit tests. The point here is coverage of the writers, so
//! that a writer which stops routing through the owner fails loudly.
//!
//! Unix-only: the invariant is a unix mode. On Windows there is no umask to
//! correct and `private_state` is a documented no-op.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use burin_tui_util::burin_dir;
use burin_tui_util::conversation_store::{
    persist_interactive_session_open, InteractiveConversationSeed,
};
use burin_tui_util::input_history;
use burin_tui_util::usage_store::{append_project_record, project_usage_store_path, UsageRecord};

const OWNER_ONLY_DIR: u32 = 0o700;
const OWNER_ONLY_FILE: u32 = 0o600;

fn mode_of(path: &Path) -> u32 {
    std::fs::metadata(path)
        .unwrap_or_else(|error| panic!("stat {}: {error}", path.display()))
        .permissions()
        .mode()
        & 0o777
}

fn assert_private_dir(path: &Path) {
    assert_eq!(
        mode_of(path),
        OWNER_ONLY_DIR,
        "{} is readable by other local accounts",
        path.display()
    );
}

fn assert_private_file(path: &Path) {
    assert_eq!(
        mode_of(path),
        OWNER_ONLY_FILE,
        "{} is readable by other local accounts",
        path.display()
    );
}

/// The load-bearing control: the directory itself. A writer that never heard of
/// `private_state` still lands inside a private directory.
#[test]
fn project_burin_dir_is_owner_only() {
    let temp = tempfile::tempdir().expect("tempdir");
    let dir = burin_dir::ensure_project_burin_dir(temp.path()).expect("ensure");
    assert_private_dir(&dir);
}

#[test]
fn conversations_subdir_is_owner_only() {
    let temp = tempfile::tempdir().expect("tempdir");
    let dir = burin_dir::ensure_project_burin_subdir(temp.path(), "conversations").expect("ensure");
    assert_private_dir(&dir);
    assert_private_dir(&temp.path().join(".burin"));
}

/// `create_dir_all` on a nested relative path also creates the intermediates.
/// An intermediate left at `0755` would expose the private leaf beneath it to a
/// directory listing, so every level has to be restricted, not just the leaf.
#[test]
fn nested_subdir_restricts_every_intermediate() {
    let temp = tempfile::tempdir().expect("tempdir");
    let leaf =
        burin_dir::ensure_project_burin_subdir(temp.path(), "personas/state").expect("ensure");
    assert_private_dir(&leaf);
    assert_private_dir(&temp.path().join(".burin/personas"));
    assert_private_dir(&temp.path().join(".burin"));
}

/// An install created by an earlier build is repaired, not left exposed for the
/// life of the project.
#[test]
fn an_existing_world_readable_dir_is_repaired() {
    let temp = tempfile::tempdir().expect("tempdir");
    let dir = temp.path().join(".burin").join("conversations");
    std::fs::create_dir_all(&dir).expect("mkdir");
    for path in [temp.path().join(".burin"), dir.clone()] {
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("loosen");
    }

    burin_dir::ensure_project_burin_subdir(temp.path(), "conversations").expect("ensure");

    assert_private_dir(&dir);
    assert_private_dir(&temp.path().join(".burin"));
}

/// The canonical interactive path opens Harn's SQLite session store. That file
/// holds prompts, assistant replies, tool I/O, and feedback annotations — the
/// same sensitivity class #5747 hardened for the old `.burin/conversations/`
/// JSON/NDJSON pair.
#[test]
fn interactive_session_artifacts_are_owner_only() {
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path().to_string_lossy().to_string();
    let artifacts = persist_interactive_session_open(
        &root,
        &InteractiveConversationSeed {
            session_id: "11111111-2222-3333-4444-555555555555",
            parent_session_id: None,
            title: Some("permission probe"),
            provider: "anthropic",
            model: "claude-opus-5",
            source: "tui",
        },
    )
    .expect("persist session open");

    assert_private_file(&artifacts.store_path);
    assert_private_dir(&temp.path().join(".harn"));
}

#[test]
fn usage_store_is_owner_only() {
    let temp = tempfile::tempdir().expect("tempdir");
    append_project_record(
        temp.path(),
        &UsageRecord {
            schema_version: 3,
            recorded_at_ms: 1_700_000_000_000,
            session_id: "session-1".to_string(),
            provider: "anthropic".to_string(),
            model: "claude-opus-5".to_string(),
            serving_base_url: None,
            inference_boundary_rule: None,
            input_tokens: Some(10),
            output_tokens: Some(20),
            cache_read_tokens: Some(0),
            cache_write_tokens: Some(0),
            cache_supported: None,
            cost_usd: Some(0.01),
            known_cost_usd: 0.01,
            provider_call_count: Some(1),
            unpriced_calls: Some(0),
            usage_unknown_calls: Some(0),
            surface: Some("tui".to_string()),
            event: None,
            completion_kind: None,
            record_id: None,
            context_hash: None,
        },
    )
    .expect("append usage");

    assert_private_file(&project_usage_store_path(temp.path()));
}

#[test]
fn prompt_history_is_owner_only() {
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path().to_string_lossy().to_string();
    input_history::append(&root, "a prompt that may carry a pasted secret", 100);

    assert_private_file(&input_history::input_history_path(&root));
}

/// The whole point of the directory control: a hypothetical future writer that
/// forgets `private_state` still cannot produce a world-readable path, because
/// the directory above it denies traversal to everyone else.
#[test]
fn a_forgetful_writer_still_lands_in_a_private_directory() {
    let temp = tempfile::tempdir().expect("tempdir");
    let dir = burin_dir::ensure_project_burin_subdir(temp.path(), "conversations").expect("ensure");
    let stray = dir.join("some-future-artifact.ndjson");
    std::fs::write(&stray, b"{}\n").expect("write");

    // The file itself is whatever the umask gave it...
    // ...but nothing outside the owner can traverse into the directory to reach it.
    assert_private_dir(&dir);
    assert_eq!(
        mode_of(&dir) & 0o077,
        0,
        "group/other retain access to {}",
        dir.display()
    );
}
