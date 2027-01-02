//! End-to-end two-agent dogfood through the REAL `burin headless` binary.
//!
//! The headline proof that the concurrent-agent coordination START-GATE
//! (`agent.peer_coordination`) fires through the full stack — headless engine ->
//! `mode/auto.harn::run_auto_mode` -> `project.peer_presence` host capability ->
//! `presence_lease` -> real `git worktree add` — and pivots agent B out of a
//! checkout that already has a live, overlapping agent A.
//!
//! Agent A is represented by a pre-seeded LIVE lease (this test process's own
//! pid and a fresh heartbeat, so the host's `kill(pid,0)` plus freshness check
//! both pass) claiming `src/foo.txt`. We then run a real `burin headless` agent
//! B, with the flag armed via a `BURIN_FLAGS_LOCAL_FILE` overlay, whose task
//! also targets `src/foo.txt`. The gate must detect A, create a sibling
//! worktree, and re-home B's lease there — proving B was steered out of the
//! shared checkout before it could clobber A.
//!
//! A background refresher keeps A's `heartbeatAt` fresh for the duration of B's
//! headless boot. Real agents heartbeat; a static seed would go stale under the
//! host's ~30s liveness window while debug/CI boots (often 25–35s) plus the
//! intent-handshake poll, and the gate would proceed alone with no worktree.
//! Mirrors `peer_intent_handshake_dogfood.rs`.
//!
//! The CONTROL run (flag OFF, the default) writes NO lease and creates NO
//! worktree: B would stay in the shared checkout. That contrast is the evidence.
//!
//! WHAT THESE TESTS DO NOT PROVE (bc#6497). Worktree creation and lease
//! re-homing are the pivot's BOOKKEEPING, not its isolation. Measured on the
//! real two-agent path, the gate returns `take_worktree`, the worktree is
//! created, the lease is re-homed — and the agent keeps editing the shared
//! checkout, because the pivot decision is made inside the Harn pipeline, long
//! after the headless runner froze the project root that `edit` resolves
//! against. Both assertions below passed in exactly that failing configuration.
//! The property that would catch it is the FILE OUTCOME: the pivoted agent's
//! edit landing in the worktree and the shared checkout going untouched. That
//! test lands with the relocation fix; until then, read a green run here as
//! "the gate fired", never as "the agent was isolated".

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

mod common;
use common::{bundled_pipelines_dir, init_seed_repo, write_provider_catalog_with_tool_support};

/// Coordination-only task; the mutating fixture additionally declares its verifier.
const FIXTURE_TASK: &str = "Edit src/foo.txt to add a helper.";
const EDIT_VERIFIER: &str = "node --test test_isolated_edit.cjs";
const ISOLATED_EDIT_MARKER: &str = "AGENT_B_WROTE";

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, false, "native")
}

/// A trivial mock model that immediately declares done — the start-gate runs
/// BEFORE the first turn, so the model never needs to act for the coordination
/// pivot to fire.
fn write_done_mock(dir: &Path) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    // Scoped fixture (bc#4969). The completion lives in the `agent.main` bucket,
    // which no auxiliary call can reach, so the number of best-effort classifier
    // calls the pipeline makes cannot change what the agent turn replays. The
    // `default` entry absorbs those auxiliary calls.
    let header = common::mock_header();
    let auxiliary = json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    });
    let done = json!({
        "id": "done",
        "scope": "agent.main",
        "consume": "sticky",
        "match": "*",
        "text": "Done.\n\n<done>##DONE##</done>"
    });
    let completion = common::completion_judge_done_mock("The coordination gate completed.");
    std::fs::write(
        &path,
        format!("{header}\n{auxiliary}\n{done}\n{completion}\n"),
    )
    .unwrap();
    path
}

/// Pre-seed a LIVE agent-A lease in `<root>/.burin/agents/` claiming `src/foo.txt`.
/// Uses THIS process's pid (alive) + a fresh heartbeat so the host's liveness
/// check (`kill(pid,0)` + freshness) sees A as live.
fn seed_live_peer_lease(root: &Path, session: &str, hot: &[&str]) {
    let dir = root.join(".burin/agents");
    std::fs::create_dir_all(&dir).unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let lease = json!({
        "sessionId": session,
        "pid": std::process::id(),
        "host": "dogfood",
        "surface": "headless",
        "startedAt": now,
        "heartbeatAt": now,
        "hotPaths": hot,
    });
    burin_tui_durable_file::replace_json(&dir.join(format!("{session}.presence.json")), &lease)
        .unwrap();
}

/// Keep a seeded peer lease's heartbeat fresh while agent B boots.
///
/// Real agents heartbeat; a static seed goes stale under the host's ~30s
/// liveness window when B's headless boot (plus the intent-handshake poll)
/// exceeds that window — the gate then proceeds alone and never pivots.
///
/// The rewrite must be atomic (`replace_json`, like the product's own lease
/// writer). The host prunes an unparseable lease on sight, so a plain
/// `fs::write` truncate-then-write racing the gate's claim-time scan makes the
/// host read a torn file, delete the peer, and proceed without the pivot this
/// suite exists to prove — and this refresher re-reads the file it just lost,
/// so the peer never comes back (observed on main, run 32760073716, bc#7136).
fn spawn_lease_heartbeat_refresher(
    root: PathBuf,
    session: String,
    stop: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let lease_path = root
            .join(".burin/agents")
            .join(format!("{session}.presence.json"));
        while !stop.load(Ordering::Relaxed) {
            if let Ok(bytes) = std::fs::read(&lease_path) {
                if let Ok(mut lease) = serde_json::from_slice::<Value>(&bytes) {
                    let now = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_secs();
                    if let Some(obj) = lease.as_object_mut() {
                        obj.insert("heartbeatAt".to_string(), json!(now));
                    }
                    let _ = burin_tui_durable_file::replace_json(&lease_path, &lease);
                }
            }
            thread::sleep(Duration::from_millis(200));
        }
    })
}

/// Arm (or, with `None`, leave OFF) the `agent.peer_coordination` flag via a
/// per-run overlay file, returning its path for `BURIN_FLAGS_LOCAL_FILE`.
fn write_flag_overlay(dir: &Path, on: bool) -> PathBuf {
    let path = dir.join("flags.local.json");
    let body = if on {
        json!({ "agent.peer_coordination": "on" })
    } else {
        json!({})
    };
    std::fs::write(&path, body.to_string()).unwrap();
    path
}

/// Inactivity budget for a run that RELOCATES.
///
/// A pivot ends its pass before the first model call and the run re-enters in the
/// worktree, so a relocating run pays two engine bring-ups. Bring-up produces no
/// activity events, and one alone is 30-40s here, so the shared single-boot
/// budget is not a meaningful bound for these — a timeout would report "the agent
/// did nothing" when what actually happened is "it booted twice under load".
const RELOCATING_INACTIVITY_TIMEOUT_SECONDS: &str = "150";

fn run_agent_b(project: &Path, catalog: &Path, mock: &Path, overlay: &Path) -> (String, i32) {
    run_agent_b_with_inactivity(
        project,
        catalog,
        mock,
        overlay,
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        FIXTURE_TASK,
    )
}

fn run_agent_b_with_inactivity(
    project: &Path,
    catalog: &Path,
    mock: &Path,
    overlay: &Path,
    inactivity: &str,
    task: &str,
) -> (String, i32) {
    let process_lane = common::acquire_headless_process_lane();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .arg("agent")
        .args([
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            inactivity,
        ])
        .arg("--llm-mock")
        .arg(mock)
        .args(["--task", task])
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("BURIN_FLAGS_LOCAL_FILE", overlay)
        .env("BURIN_AGENT_SURFACE", "headless")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // An ordinary checkout has its own trust decision. Putting Burin's home
    // inside it would make the checkout a boundary that cannot grant trust.
    let home = project.parent().unwrap().join("user");
    command
        .envs(common::burin_home_outside(&home, project, true))
        .env("CARGO_HOME", home.join("cargo-home"));
    process_lane.apply_isolation(&mut command);
    let output = command.output().expect("spawn burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    common::assert_workspace_was_trusted(&stdout, project);
    (stdout, output.status.code().unwrap_or(-1))
}

/// The `--print-json` run envelope (the last JSON object on stdout).
fn run_envelope(stdout: &str) -> Value {
    stdout
        .lines()
        .rev()
        .map(str::trim)
        .filter(|line| line.starts_with('{'))
        .find_map(|line| serde_json::from_str::<Value>(line).ok())
        .or_else(|| serde_json::from_str::<Value>(stdout).ok())
        .unwrap_or(Value::Null)
}

fn sibling_worktrees(root: &Path) -> Vec<PathBuf> {
    let parent = root.parent().unwrap();
    let prefix = format!(
        "{}-peer-",
        root.file_name().and_then(|n| n.to_str()).unwrap_or("")
    );
    std::fs::read_dir(parent)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.starts_with(&prefix))
                .unwrap_or(false)
        })
        .collect()
}

#[test]
fn headless_agent_b_pivots_to_worktree_when_peer_overlaps() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_done_mock(&root);
    let overlay = write_flag_overlay(&root, true);

    // Agent A is live in this checkout, claiming the file B also wants.
    seed_live_peer_lease(&root, "agent-A", &["src/foo.txt"]);
    let stop = Arc::new(AtomicBool::new(false));
    let refresher =
        spawn_lease_heartbeat_refresher(root.clone(), "agent-A".to_string(), stop.clone());

    let (stdout, code) = run_agent_b_with_inactivity(
        &root,
        &catalog,
        &mock,
        &overlay,
        RELOCATING_INACTIVITY_TIMEOUT_SECONDS,
        FIXTURE_TASK,
    );
    stop.store(true, Ordering::Relaxed);
    let _ = refresher.join();
    assert_eq!(code, 0, "agent B run failed: {stdout}");

    // The pivot, read off the run envelope rather than inferred from the side
    // effects below. Before bc#6497 the decision was unobservable, so a gate that
    // never fired and a gate that fired and did nothing useful produced the same
    // evidence.
    //
    // Keyed on the RELOCATION, not on the final `peer_coordination` receipt: a
    // pivot now ends its pass before the first model call and the run re-enters in
    // the worktree, so the receipt on the envelope belongs to that second pass and
    // correctly reads `proceed` — from inside the worktree there is no peer to
    // overlap. The relocation is the record that a pivot happened at all.
    let envelope = run_envelope(&stdout);
    let relocation = &envelope["peer_coordination_relocation"];
    assert!(
        relocation.is_object(),
        "the run must report its relocation; got {relocation}\nstdout: {stdout}"
    );
    assert_eq!(
        std::fs::canonicalize(relocation["from"].as_str().unwrap_or_default()).ok(),
        std::fs::canonicalize(&root).ok(),
        "the relocation must name the checkout it left; got {relocation}"
    );
    // The second pass settled in the worktree with no peer to contend with.
    let gate = &envelope["peer_coordination"];
    assert_eq!(
        gate["verdict"].as_str(),
        Some("proceed"),
        "the re-entered pass runs unopposed in the worktree; got {gate}"
    );
    // The lease identity the claim was made under. It must be the run's real
    // session, not a per-call uuid: a lease keyed on an invented id can never be
    // refreshed by a later heartbeat, which is what kept every heartbeat
    // answering `refreshed: false`.
    assert_eq!(
        gate["session_id"].as_str(),
        envelope["session_id"].as_str(),
        "the gate must claim under the run's session id; got {gate}"
    );

    // PROOF: the gate created a sibling worktree and re-homed B's lease there.
    let worktrees = sibling_worktrees(&root);
    assert_eq!(
        worktrees.len(),
        1,
        "exactly one isolation worktree should exist; got {worktrees:?}\nstdout: {stdout}"
    );
    let worktree = &worktrees[0];
    assert!(
        worktree
            .join(".burin/agents")
            .read_dir()
            .map(|mut d| d.next().is_some())
            .unwrap_or(false),
        "B's lease was re-homed into the worktree's .burin/agents/"
    );
    // B's lease is in the WORKTREE, not the original checkout (A still owns the
    // original) — the no-clobber isolation.
    assert!(
        worktree
            .join(".burin/agents/agent-B.presence.json")
            .exists()
            || worktree
                .join(".burin/agents")
                .read_dir()
                .unwrap()
                .flatten()
                .any(|e| e.file_name().to_string_lossy().contains("presence")),
        "the worktree carries an agent lease"
    );

    // Cleanup the worktree registration so the tempdir can drop cleanly.
    let _ = Command::new("git")
        .arg("-C")
        .arg(&root)
        .args(["worktree", "remove", "--force"])
        .arg(worktree)
        .status();
}

#[test]
fn headless_control_flag_off_creates_no_worktree() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_done_mock(&root);
    let overlay = write_flag_overlay(&root, false); // flag OFF (default)

    // Same live, overlapping peer — but with coordination OFF the gate is a no-op.
    seed_live_peer_lease(&root, "agent-A", &["src/foo.txt"]);

    let (stdout, code) = run_agent_b(&root, &catalog, &mock, &overlay);
    assert_eq!(code, 0, "control run failed: {stdout}");

    // CONTROL: the gate reports `disabled` rather than being silently absent.
    // "Nothing happened" is otherwise indistinguishable from "the pipeline never
    // reached the gate", which would make this control vacuous.
    let gate = &run_envelope(&stdout)["peer_coordination"];
    assert_eq!(
        gate["verdict"].as_str(),
        Some("disabled"),
        "flag OFF must report the disabled verdict; got {gate}\nstdout: {stdout}"
    );

    // No isolation worktree — B would stay in the shared checkout and could
    // clobber A. This is the behavior the gate exists to change.
    let worktrees = sibling_worktrees(&root);
    assert!(
        worktrees.is_empty(),
        "flag OFF must NOT pivot; found worktrees {worktrees:?}"
    );
}

/// The lease identity must be the RUN's session, one value shared by every call
/// site — not something the pipeline derives per call.
///
/// `coordination_session_id` used to read `harness.agent.current_id()`, which
/// answers with the run's session at the start-gate but with a freshly minted
/// per-turn uuid inside the post-turn callback, and fell back to minting a uuid
/// of its own when that came back empty. The lease was therefore claimed under
/// one id and every later heartbeat looked up another, so the host answered
/// `{refreshed: false}` forever and the lease went stale ~30s into its own run
/// (`presence_lease::STALE_AFTER_SECS`) — invisible to any peer that started
/// later, which is most of them, since a headless boot takes 30-40s.
///
/// This asserts the mechanism (one identity, sourced from the host) rather than
/// an observed heartbeat bump: `heartbeatAt` is whole seconds, and a mock run's
/// Harn phase can fit inside one, so a `heartbeatAt > startedAt` assertion would
/// be a coin flip. Identity equality is exact and is the thing that broke.
#[test]
fn lease_is_claimed_under_the_run_session_id() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_done_mock(&root);
    let overlay = write_flag_overlay(&root, true);

    // No peer: the gate proceeds and writes MY lease, which is the artifact under
    // test. Isolation is not in play here.
    let (stdout, code) = run_agent_b(&root, &catalog, &mock, &overlay);
    assert_eq!(code, 0, "run failed: {stdout}");

    let envelope = run_envelope(&stdout);
    let session_id = envelope["session_id"]
        .as_str()
        .expect("the run envelope carries a session id");
    let gate = &envelope["peer_coordination"];
    assert_eq!(
        gate["verdict"].as_str(),
        Some("proceed"),
        "a lone agent proceeds; got {gate}"
    );
    assert_eq!(
        gate["session_id"].as_str(),
        Some(session_id),
        "the gate must claim under the run's session id, not a minted one; got {gate}"
    );

    // The lease on disk is keyed by that same identity, so the turn-boundary
    // heartbeat — which resolves the id from the same host-published source —
    // addresses the file that actually exists.
    let leases: Vec<String> = root
        .join(".burin/agents")
        .read_dir()
        .expect("the gate wrote a lease directory")
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| name.ends_with(".presence.json"))
        .collect();
    assert_eq!(
        leases,
        vec![format!("{session_id}.presence.json")],
        "exactly one lease, named for the run's session; got {leases:?}"
    );

    let lease: Value = serde_json::from_slice(
        &std::fs::read(
            root.join(".burin/agents")
                .join(format!("{session_id}.presence.json")),
        )
        .unwrap(),
    )
    .unwrap();
    assert_eq!(
        lease["sessionId"].as_str(),
        Some(session_id),
        "the lease body names the run's session too"
    );
    assert!(
        lease["heartbeatAt"].as_u64().unwrap_or(0) >= lease["startedAt"].as_u64().unwrap_or(0),
        "heartbeat must never move backwards: {lease}"
    );
}

/// bc#6598. The pivot is only useful if the agent can work where it was sent.
///
/// A `git worktree` is a different path, so the checkout's trust entry cannot
/// cover it, and the directory does not exist until Burin makes it — there is
/// no moment at which the user could have trusted it. Before this, the gate
/// created the tree, re-homed the lease, relocated the agent, and every write,
/// command, and network call in the destination was denied: isolation working
/// and the work impossible.
///
/// Driven through the real gate rather than by calling the trust API, because
/// the claim is about what the product does, and the grant has to survive being
/// reached the way the product reaches it.
#[test]
fn the_isolation_worktree_is_trusted_so_the_relocated_agent_can_work() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_done_mock(&root);
    let overlay = write_flag_overlay(&root, true);

    // The user trusts their own checkout. That is the precondition the grant
    // derives from, and without it the grant correctly refuses.
    let home = parent.path().join("user/burin-home");

    seed_live_peer_lease(&root, "agent-A", &["src/foo.txt"]);
    let stop = Arc::new(AtomicBool::new(false));
    let refresher =
        spawn_lease_heartbeat_refresher(root.clone(), "agent-A".to_string(), stop.clone());
    let (stdout, code) = run_agent_b(&root, &catalog, &mock, &overlay);
    stop.store(true, Ordering::Relaxed);
    let _ = refresher.join();
    assert_eq!(code, 0, "agent B run failed: {stdout}");

    let worktrees = sibling_worktrees(&root);
    assert_eq!(
        worktrees.len(),
        1,
        "control: the pivot must actually have happened, or this test proves \
         nothing about the destination; got {worktrees:?}\nstdout: {stdout}"
    );
    let worktree = &worktrees[0];

    // The grant is a normal ledger entry, and it says where it came from.
    let ledger: Value = serde_json::from_str(
        &std::fs::read_to_string(home.join("workspace-trust.json")).expect("read ledger"),
    )
    .expect("ledger json");
    let normalized = std::fs::canonicalize(worktree)
        .unwrap_or_else(|_| worktree.clone())
        .to_string_lossy()
        .into_owned();
    let entry = ledger["entries"]
        .as_array()
        .expect("entries")
        .iter()
        .find(|entry| entry["path"].as_str() == Some(normalized.as_str()))
        .unwrap_or_else(|| panic!("no trust entry for the worktree\nledger: {ledger:#}"));
    assert_eq!(entry["trustLevel"].as_str(), Some("trusted"));
    assert_eq!(
        entry["derivedFrom"]["operation"].as_str(),
        Some("peer_coordination_isolation_worktree"),
        "the grant must record what produced it, or it is magic rather than \
         an auditable decision; entry: {entry:#}"
    );

    // What that buys, read off the merged policy the destination actually gets.
    // Harn evaluates this same document, so a rule absent here is absent for it
    // too — asserting the ledger alone would only prove a file was written.
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .arg("headless")
        .arg("--project")
        .arg(worktree)
        .arg("--print-json")
        .args(["permissions", "list"])
        .env("BURIN_TESTING", "1")
        .env("BURIN_HOME", &home)
        .stdin(std::process::Stdio::null());
    let output = command.output().expect("permissions list");
    let listed = String::from_utf8_lossy(&output.stdout);
    assert!(
        !listed.contains("workspace-untrusted-read-only"),
        "the destination still carries the untrusted-workspace denial, so the \
         relocated agent cannot write: {listed}"
    );

    let _ = Command::new("git")
        .arg("-C")
        .arg(&root)
        .args(["worktree", "remove", "--force"])
        .arg(worktree)
        .status();
}

/// An `edit` mock: one `exact_patch` replacing ORIGINAL, verify, then done. Unlike
/// `write_done_mock` this agent actually MUTATES, which is the only way the
/// isolation property is observable at all.
fn write_edit_mock(dir: &Path) -> PathBuf {
    let path = dir.join("llm-mock-edit.jsonl");
    let header = common::mock_header();
    let auxiliary = json!({
        "id": "auxiliary", "scope": "default", "consume": "sticky",
        "match": "*", "text": "generic"
    });
    let edit = json!({
        "id": "edit", "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [{
            "name": "edit",
            "arguments": {
                "action": "exact_patch",
                "path": "src/foo.txt",
                "old_string": "ORIGINAL\n",
                "new_string": format!("{ISOLATED_EDIT_MARKER}\n"),
            }
        }]
    });
    let verify = json!({
        "id": "verify", "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [{"name": "verify", "arguments": {}}]
    });
    let done = json!({
        "id": "done", "scope": "agent.main", "consume": "sticky",
        "match": "*", "text": "Done.\n\n<done>##DONE##</done>"
    });
    let completion = common::completion_judge_done_mock("The isolated edit completed.");
    std::fs::write(
        &path,
        format!("{header}\n{auxiliary}\n{edit}\n{verify}\n{done}\n{completion}\n"),
    )
    .unwrap();
    path
}

/// Track the real verifier so the isolation worktree carries the same check.
fn seed_edit_verifier(root: &Path) {
    let expected = format!("{ISOLATED_EDIT_MARKER}\n");
    std::fs::write(
        root.join("test_isolated_edit.cjs"),
        format!(
            r#"const {{ readFileSync }} = require("node:fs");
const assert = require("node:assert/strict");
const {{ test }} = require("node:test");

test("the isolated edit landed", () => {{
  assert.equal(readFileSync("src/foo.txt", "utf8"), {expected:?});
}});
"#
        ),
    )
    .expect("write isolated edit verifier");
    common::git(root, &["add", "test_isolated_edit.cjs"]);
    common::git(root, &["commit", "-q", "-m", "seed isolated edit verifier"]);
}

/// THE ISOLATION PROPERTY: a pivoted agent's work lands in the worktree, and the
/// shared checkout is untouched by it.
///
/// Stated as a file outcome because every weaker signal was true while the
/// isolation was ineffective (bc#6497): the gate reported `take_worktree`, the
/// worktree existed, and the lease had been re-homed into it, all while the agent
/// went on editing the shared checkout.
///
/// The shared checkout's `src/foo.txt` is pre-set to `PEER_ALREADY_WROTE`, so the
/// agent's `old_string: "ORIGINAL"` patch CANNOT apply there. The worktree's copy
/// is still `ORIGINAL`, where it applies cleanly. That makes the two outcomes
/// mechanically distinguishable rather than a matter of interpretation — an edit
/// that succeeded can only have run in the worktree.
#[test]
fn pivoted_agent_edit_lands_in_the_worktree_not_the_shared_checkout() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    seed_edit_verifier(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_edit_mock(&root);
    let overlay = write_flag_overlay(&root, true);
    let task = format!("{FIXTURE_TASK} Verification command: `{EDIT_VERIFIER}`.");

    seed_live_peer_lease(&root, "agent-A", &["src/foo.txt"]);
    let stop = Arc::new(AtomicBool::new(false));
    let refresher =
        spawn_lease_heartbeat_refresher(root.clone(), "agent-A".to_string(), stop.clone());

    // Peer A "already wrote" here, so the patch can only land in a worktree.
    std::fs::write(root.join("src/foo.txt"), "PEER_ALREADY_WROTE\n").unwrap();

    let (stdout, code) = run_agent_b_with_inactivity(
        &root,
        &catalog,
        &mock,
        &overlay,
        RELOCATING_INACTIVITY_TIMEOUT_SECONDS,
        &task,
    );
    stop.store(true, Ordering::Relaxed);
    let _ = refresher.join();
    assert_eq!(code, 0, "agent B run failed: {stdout}");

    let envelope = run_envelope(&stdout);
    let product_session = &envelope["completion_receipt"]["product_session"];
    assert_eq!(product_session["passed"], true, "{product_session}");
    assert_eq!(
        product_session["any_verification_ran"], true,
        "{product_session}"
    );
    assert_eq!(
        product_session["declared_verifier_passed"], true,
        "{product_session}"
    );
    assert_eq!(
        product_session["declared_verify_command"], EDIT_VERIFIER,
        "{product_session}"
    );

    // The pivot must be LOUD: a run that relocated has to say where its work
    // went, or the user cannot find it.
    let relocation = &envelope["peer_coordination_relocation"];
    assert!(
        relocation.is_object(),
        "a relocated run must report where it went; got {relocation}\nstdout: {stdout}"
    );
    let destination = relocation["to"]
        .as_str()
        .expect("the relocation names a destination");

    let worktrees = sibling_worktrees(&root);
    assert_eq!(
        worktrees.len(),
        1,
        "exactly one isolation worktree; got {worktrees:?}"
    );
    let worktree = &worktrees[0];
    assert_eq!(
        std::fs::canonicalize(worktree).unwrap(),
        std::fs::canonicalize(destination).unwrap(),
        "the reported destination must be the worktree the run actually used"
    );

    // THE PROPERTY, both halves.
    assert_eq!(
        std::fs::read_to_string(worktree.join("src/foo.txt")).unwrap(),
        format!("{ISOLATED_EDIT_MARKER}\n"),
        "the pivoted agent's edit must land in the worktree"
    );
    assert_eq!(
        std::fs::read_to_string(root.join("src/foo.txt")).unwrap(),
        "PEER_ALREADY_WROTE\n",
        "the shared checkout must be untouched by the pivoted agent"
    );
    // And the edit genuinely applied rather than being silently skipped — an
    // agent that never edited would also leave both files as asserted above.
    let applied = envelope["tool_call_events"]
        .as_array()
        .map(|events| {
            events.iter().any(|event| {
                event["tool_name"] == "edit"
                    && event["raw_output"]["data"]["edit_outcome"]["edit_status"] == "applied_clean"
            })
        })
        .unwrap_or(false);
    assert!(
        applied,
        "the edit must report applied_clean, not merely leave the files looking right\nstdout: {stdout}"
    );

    let _ = Command::new("git")
        .arg("-C")
        .arg(&root)
        .args(["worktree", "remove", "--force"])
        .arg(worktree)
        .status();
}
