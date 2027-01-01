//! End-to-end TWO-AGENT intent-handshake dogfood through the REAL
//! `burin headless` binary and the REAL `project.peer_message` host capability.
//!
//! This is the headline proof of the Agent Coordination Protocol increment
//! (`docs/design/agent-coordination-protocol.md`): the #3092 start-gate no longer
//! pivots BLIND on overlap — it ASKS the overlapping peer whether it still needs
//! the contended paths, and a peer that has moved on can tell the newcomer to
//! PROCEED IN PLACE instead of forcing an unnecessary worktree.
//!
//! Setup. Agent A is represented by a pre-seeded LIVE lease (this test process's
//! pid + a fresh heartbeat) claiming `src/foo.txt` — exactly the scenario that
//! makes `headless_agent_b_pivots_to_worktree_when_peer_overlaps` pivot. A genuine
//! RESPONDER thread plays A's side of the A2A handshake: it polls the agents dir
//! for any inbound `intent_query`, learns the querier's session id FROM THE QUERY
//! ITSELF (the `from` field — no out-of-band id sharing, just like the real
//! `respond_to_intent_queries`), and replies with an `intent_verdict: release`
//! addressed back to the querier. Agent B then runs a real `burin headless` agent
//! with the flag armed, targeting the same `src/foo.txt`.
//!
//! PROOF: with the peer RELEASING, agent B's gate proceeds in the shared checkout
//! and creates NO isolation worktree — the opposite of the blind-pivot baseline.
//! The handshake demonstrably flipped the decision.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use serde_json::{json, Value};

mod common;
use common::{bundled_pipelines_dir, init_seed_repo, write_provider_catalog_with_tool_support};

/// The task every fixture in this file runs. The judge mock derives its
/// acceptance-row id from this exact string, so the two must not drift.
const FIXTURE_TASK: &str = "Edit src/foo.txt to add a helper.";

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, false, "native")
}

/// A trivial mock model that immediately declares done.
///
/// Scoped fixture (bc#4969): the completion lives in the `agent.main` bucket,
/// which no auxiliary call can reach, so a best-effort classifier firing before
/// the turn cannot consume it and leave the turn replaying a placeholder. The
/// `default` entry absorbs those auxiliary calls.
fn write_done_mock(dir: &Path) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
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

/// Agent A's responder: poll the agents dir for any inbound `intent_query`,
/// learn the querier's session id from the query's `from` field, and reply with
/// an `intent_verdict: release` (A has finished with the contended paths). This
/// is exactly what `respond_to_intent_queries` does, written here as a tiny
/// out-of-process responder so the demo is a genuine two-party handshake — A
/// never learns B's session id out of band; it reads it off the query.
fn spawn_release_responder(
    root: PathBuf,
    as_peer: String,
    stop: Arc<AtomicBool>,
) -> std::thread::JoinHandle<bool> {
    std::thread::spawn(move || {
        let agents = root.join(".burin/agents");
        // Poll at 20ms granularity until B exits (the `stop` flag) or ~90s — the
        // headless boot + gate can take ~10s, so a short window would expire
        // before B even sends its query.
        for _ in 0..4500 {
            if stop.load(Ordering::Relaxed) {
                break;
            }
            // Keep agent A's lease LIVE: a real running agent heartbeats, and the
            // host prunes a lease whose heartbeat is older than ~30s. Under load,
            // B's headless boot can exceed 30s, so without this refresh A would be
            // pruned before B's gate scans and the overlap (and thus the
            // handshake) would never trigger. Rewrite A's heartbeat each tick.
            //
            // Through the SAME durable replace the product's own `write_lease`
            // uses, never a plain write. A plain write truncates first, and this
            // loop performs hundreds of them across one run; a scan that reads
            // during any one of those windows sees an unparseable lease. That is
            // how this test lost agent A intermittently on a loaded runner and
            // reported `peer_count: 0` with a heartbeat milliseconds old.
            let lease_path = agents.join(format!("{as_peer}.presence.json"));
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
            if let Ok(entries) = std::fs::read_dir(&agents) {
                for entry in entries.flatten() {
                    let p = entry.path();
                    if !p
                        .file_name()
                        .and_then(|n| n.to_str())
                        .map(|n| n.ends_with(".inbox"))
                        .unwrap_or(false)
                    {
                        continue;
                    }
                    // This `<id>.inbox` belongs to the querier (B). Scan it for a
                    // pending intent_query and answer it.
                    if let Ok(msgs) = std::fs::read_dir(&p) {
                        for m in msgs.flatten() {
                            let mp = m.path();
                            let name = mp.file_name().and_then(|n| n.to_str()).unwrap_or("");
                            if !name.ends_with(".json") || name.contains(".json.tmp.") {
                                continue;
                            }
                            let Ok(bytes) = std::fs::read(&mp) else {
                                continue;
                            };
                            let Ok(msg) = serde_json::from_slice::<Value>(&bytes) else {
                                continue;
                            };
                            if msg.get("kind").and_then(Value::as_str) != Some("intent_query") {
                                continue;
                            }
                            let querier = msg.get("from").and_then(Value::as_str).unwrap_or("");
                            let query_id = msg.get("id").and_then(Value::as_str).unwrap_or("");
                            if querier.is_empty() {
                                continue;
                            }
                            // Reply: write an intent_verdict into the QUERIER's
                            // OWN inbox (`<querier>.inbox/`), addressed from us.
                            // B sent its query into OUR inbox (`<peer>.inbox/`),
                            // and polls its OWN inbox for the verdict — so the
                            // reply must land there, not back in our inbox.
                            let reply = json!({
                                "id": format!("verdict-{query_id}"),
                                "from": as_peer,
                                "to": querier,
                                "ts": std::time::SystemTime::now()
                                    .duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(),
                                "kind": "intent_verdict",
                                "reply_to": query_id,
                                "data": { "verdict": "release" }
                            });
                            let querier_inbox =
                                agents.join(format!("{}.inbox", sanitize_id(querier)));
                            let _ = std::fs::create_dir_all(&querier_inbox);
                            let reply_path = querier_inbox.join("verdict-reply.json");
                            let _ = std::fs::write(
                                &reply_path,
                                serde_json::to_vec_pretty(&reply).unwrap(),
                            );
                            return true;
                        }
                    }
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        false
    })
}

/// Mirror the host `presence_lease::sanitize` so the responder writes the
/// querier's inbox to the SAME path the querier reads. (For a UUIDv7 session id
/// this is identity, but we mirror it exactly for robustness.)
fn sanitize_id(id: &str) -> String {
    let cleaned: String = id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches('.').to_string();
    if trimmed.is_empty() {
        "session".to_string()
    } else {
        trimmed
    }
}

fn run_agent_b(project: &Path, catalog: &Path, mock: &Path, overlay: &Path) -> (String, i32) {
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
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        ])
        .arg("--llm-mock")
        .arg(mock)
        .args(["--task", FIXTURE_TASK])
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("BURIN_FLAGS_LOCAL_FILE", overlay)
        .env("BURIN_AGENT_SURFACE", "headless")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // Provisions the workspace-trust ledger as well as BURIN_HOME. A turn that
    // drives a mutating tool without it is denied inside the replayed turn, and
    // the symptom reads as "the model never called the tool" (bc#6599).
    common::with_hermetic_burin_home(&mut command, project);
    process_lane.apply_isolation(&mut command);
    let output = command.output().expect("spawn burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    common::assert_workspace_was_trusted(&stdout, project);
    (stdout, output.status.code().unwrap_or(-1))
}

// The slowest cross-process dogfood in the suite: it spawns the REAL burin
// headless binary AND a responder thread that polls at 20ms for up to ~90s of
// wall clock when agent B is slow to boot or never overlaps.
//
// It was `#[ignore]`d off the per-PR path for that cost and for flakiness. The
// flakiness was the fixture standing the completion judge down through a key
// Harn's replay-header schema rejects, which meant this fixture never loaded
// and the run died before the handshake it is named for. Answering the judge
// instead makes it deterministic: four consecutive runs passed here, between 50
// and 81 seconds. Cost is real and the run is not fast, so if the per-PR budget
// needs it back, gate it by wall clock rather than by hiding a test that works.
#[test]
fn headless_intent_handshake_release_lets_agent_b_proceed_in_place() {
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().join("checkout");
    init_seed_repo(&root);
    let catalog = write_provider_catalog(&root);
    let mock = write_done_mock(&root);
    let overlay = write_flag_overlay(&root, true);

    // Agent A is live in this checkout, claiming the file B also wants — the same
    // overlap that makes the blind gate pivot.
    seed_live_peer_lease(&root, "agent-A", &["src/foo.txt"]);

    // A's responder: answer B's intent_query with "release".
    let stop = Arc::new(AtomicBool::new(false));
    let responder = spawn_release_responder(root.clone(), "agent-A".to_string(), stop.clone());

    let (stdout, code) = run_agent_b(&root, &catalog, &mock, &overlay);
    stop.store(true, Ordering::Relaxed);
    let answered = responder.join().unwrap_or(false);

    assert_eq!(code, 0, "agent B run failed: {stdout}");
    assert!(
        answered,
        "the responder should have observed B's intent_query and replied 'release'\nstdout: {stdout}"
    );

    // PROOF: because the overlapping peer RELEASED the paths via the handshake,
    // B proceeded in the shared checkout — NO isolation worktree was created.
    // (Contrast `headless_agent_b_pivots_to_worktree_when_peer_overlaps`, the
    // identical overlap WITHOUT a releasing responder, which DOES pivot.)
    let worktrees = sibling_worktrees(&root);
    assert!(
        worktrees.is_empty(),
        "a released handshake must let B proceed in place, NOT pivot; found {worktrees:?}\nstdout: {stdout}"
    );
}
