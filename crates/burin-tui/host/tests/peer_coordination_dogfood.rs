//! Two-agent dogfood: the headline proof that concurrent-agent coordination
//! prevents one agent from clobbering another in a SHARED working copy.
//!
//! Both "agents" target the same file (`src/foo.txt`). We drive the real
//! `project.peer_presence` host capability (the same code path the Harn
//! start-gate calls via `host_call`) over a real git checkout:
//!
//!   * Agent A claims first  => verdict `proceed`, edits `src/foo.txt` in the
//!     ORIGINAL checkout.
//!   * Agent B claims second, overlapping A's hot paths => verdict
//!     `take_worktree`; the host creates a sibling worktree and B edits
//!     `src/foo.txt` THERE.
//!
//! We then assert NO interleaving / last-writer-wins corruption: A's content
//! survives in the original checkout and B's content lives in the worktree.
//!
//! The CONTROL (no coordination — both agents stay in the original checkout, as
//! the flag-OFF posture does) DOES clobber: the second writer's content wins and
//! the first is lost. That contrast is the empirical evidence the coordination
//! gate is load-bearing.

use std::path::{Path, PathBuf};
use std::process::Command;

use burin_tui_host::BurinHostResponder;
use burin_tui_protocol::{HostResponder, HostResponse};
use serde_json::{json, Value};
use tempfile::TempDir;

fn git(root: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .status()
        .expect("spawn git");
    assert!(status.success(), "git {args:?} failed");
}

/// A minimal initialized git repo with a committed `src/foo.txt` both agents want
/// to edit.
fn init_repo() -> TempDir {
    let dir = TempDir::new().unwrap();
    let root = dir.path();
    git(root, &["init", "-q", "-b", "main"]);
    git(root, &["config", "user.email", "dogfood@test"]);
    git(root, &["config", "user.name", "Dogfood"]);
    git(root, &["config", "commit.gpgsign", "false"]);
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(root.join("src/foo.txt"), "ORIGINAL\n").unwrap();
    git(root, &["add", "."]);
    git(root, &["commit", "-q", "-m", "seed"]);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
    dir
}

fn host_call(r: &BurinHostResponder, name: &str, args: Value) -> Value {
    match r.respond("host/call", &json!({ "name": name, "args": args })) {
        HostResponse::Ok(v) => v,
        HostResponse::Err { code, message } => panic!("host err {code}: {message}"),
    }
}

/// Simulate one agent's edit of the contended file in its assigned checkout.
fn agent_edit(checkout: &Path, marker: &str) {
    std::fs::create_dir_all(checkout.join("src")).unwrap();
    std::fs::write(checkout.join("src/foo.txt"), format!("{marker}\n")).unwrap();
}

#[test]
fn two_agents_overlapping_no_clobber_via_worktree_pivot() {
    let repo = init_repo();
    let root = repo.path();

    // --- Agent A: claims first, no peer => proceed, edits in the original. ---
    let a = BurinHostResponder::new(root.to_path_buf());
    let a_claim = host_call(
        &a,
        "project.peer_presence",
        json!({
            "op": "claim",
            "session_id": "agent-A",
            "surface": "headless",
            "hot_paths": ["src/foo.txt"],
        }),
    );
    assert_eq!(
        a_claim["verdict"], "proceed",
        "first agent proceeds: {a_claim}"
    );
    agent_edit(root, "AGENT_A_EDIT");

    // --- Agent B: claims second, overlapping => host pivots to a worktree. ---
    let b = BurinHostResponder::new(root.to_path_buf());
    let b_claim = host_call(
        &b,
        "project.peer_presence",
        json!({
            "op": "claim",
            "session_id": "agent-B",
            "surface": "headless",
            "hot_paths": ["src/foo.txt"],
        }),
    );
    assert_eq!(
        b_claim["verdict"], "take_worktree",
        "second overlapping agent must pivot: {b_claim}"
    );
    let worktree = PathBuf::from(
        b_claim["worktree_path"]
            .as_str()
            .expect("worktree_path present"),
    );
    assert!(worktree.exists(), "worktree was created at {worktree:?}");
    assert_ne!(
        worktree.canonicalize().unwrap(),
        root.canonicalize().unwrap(),
        "B's worktree is a DISTINCT checkout"
    );

    // B does its edit in the worktree (where the gate sent it).
    agent_edit(&worktree, "AGENT_B_EDIT");

    // --- NO-CLOBBER PROOF: each agent's content is intact in its own checkout. ---
    let a_content = std::fs::read_to_string(root.join("src/foo.txt")).unwrap();
    let b_content = std::fs::read_to_string(worktree.join("src/foo.txt")).unwrap();
    assert_eq!(
        a_content, "AGENT_A_EDIT\n",
        "A's edit survives in the original"
    );
    assert_eq!(
        b_content, "AGENT_B_EDIT\n",
        "B's edit lives in the worktree"
    );
    assert_ne!(a_content, b_content, "no last-writer-wins collapse");

    // The original checkout's working tree shows ONLY A's change (B never touched
    // it) — the git-status evidence of isolation.
    let status = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["status", "--porcelain", "src/foo.txt"])
        .output()
        .unwrap();
    let status = String::from_utf8_lossy(&status.stdout);
    assert!(
        status.contains("foo.txt"),
        "original shows A's uncommitted edit: {status:?}"
    );

    // The original now lists B as a live peer in its (re-homed) lease set? No —
    // B's lease moved to the worktree. The original sees only A. A third agent
    // landing in the worktree sees B.
    let from_worktree = BurinHostResponder::new(worktree.clone());
    let peers = host_call(
        &from_worktree,
        "project.peer_presence",
        json!({ "op": "peers", "session_id": "agent-C" }),
    );
    let names: Vec<String> = peers["peers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["sessionId"].as_str().unwrap_or("").to_string())
        .collect();
    assert!(
        names.contains(&"agent-B".to_string()),
        "worktree carries B's lease: {names:?}"
    );
}

#[test]
fn control_without_coordination_clobbers() {
    // The flag-OFF / no-coordination posture: both agents stay in the ONE
    // checkout and write the same file. The second write wins; the first is lost.
    // This is exactly the corruption the coordination gate prevents.
    let repo = init_repo();
    let root = repo.path();

    agent_edit(root, "AGENT_A_EDIT");
    // No lease, no scan, no pivot — B writes straight over A.
    agent_edit(root, "AGENT_B_EDIT");

    let content = std::fs::read_to_string(root.join("src/foo.txt")).unwrap();
    assert_eq!(
        content, "AGENT_B_EDIT\n",
        "last writer wins => A's work is gone"
    );
    assert!(!content.contains("AGENT_A_EDIT"), "A's edit was clobbered");
}
