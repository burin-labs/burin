//! T1 deterministic-warm capability tier + default session warm (engine side).
//!
//! The engine reads `BURIN_EVAL_CAPABILITY_TIER` ∈ {t0,t1,t2} (default t0 when
//! unset) and, at `t1`/`t2`, deterministically pre-warms the workspace code
//! index at the configurator seam — a pure in-process VM call, NO agent loop,
//! NO model. Independently, product sessions restore/background-warm the index
//! unless `BURIN_CODE_INDEX_SESSION_WARM=0`.
//!
//! These tests drive the REAL in-process engine (`ChannelTransport`) — the seam
//! the interactive TUI and the headless eval host share — with a probe whose
//! FIRST action is `harness.code_index.stats({})`. Product-warm probes then
//! observe readiness in that same session; cold and T1 probes never wait.

use std::time::Duration;

use burin_tui_engine::{
    CapabilityTier, BURIN_CODE_INDEX_SESSION_WARM_ENV, BURIN_EVAL_CAPABILITY_TIER_ENV,
};
use harn_hostlib::code_index::CodeIndexSnapshot;
use serde_json::Value;
use tokio::sync::Mutex;

mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::{run_engine_probe, EnvGuard};

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const HARN_ENV_VARS: [&str; 4] = [
    "HARN_PROJECT_ROOT",
    "HARN_STATE_DIR",
    BURIN_EVAL_CAPABILITY_TIER_ENV,
    BURIN_CODE_INDEX_SESSION_WARM_ENV,
];

/// Probe pipeline: read code-index stats BEFORE doing anything else. The
/// deterministic fields (`indexed_files`, `trigrams`, `words`, `memory_bytes`)
/// are set-size facts of the frozen tree; `last_rebuild_unix_ms` is the only
/// timestamp (`warmed` collapses it to a bool so the envelope stays
/// timestamp-free and byte-comparable across runs).
const PROBE_PIPELINE: &str = r#"
fn main(harness: Harness) {
  let s = harness.code_index.stats({})
  if wait_for_warm {
    const deadline_ms = harness.clock.monotonic_ms() + 30000
    while s.indexed_files != 2 && harness.clock.monotonic_ms() < deadline_ms {
      harness.clock.sleep_ms(10)
      s = harness.code_index.stats({})
    }
  }
  const warmed = type_of(s.last_rebuild_unix_ms) == "int" && s.last_rebuild_unix_ms > 0
  const envelope = json_stringify({
    indexed_files: s.indexed_files,
    trigrams: s.trigrams,
    words: s.words,
    memory_bytes: s.memory_bytes,
    warmed: warmed,
    restored_snapshot_marker: s.last_rebuild_unix_ms == 1,
  })
  // ACP presents the typed response without a workspace mutation.
  harness.runtime.emit_response({text: envelope})
  return envelope
}
"#;

/// Materialize a small, FROZEN fixture tree. Content is fixed so the index is a
/// pure function of the tree — the determinism contract.
fn write_fixture_tree(root: &std::path::Path) {
    std::fs::create_dir_all(root.join("src")).expect("mkdir src");
    std::fs::write(
        root.join("src/alpha.rs"),
        "pub fn alpha() -> i32 {\n    let total = beta() + 1;\n    total\n}\n\nfn beta() -> i32 {\n    42\n}\n",
    )
    .expect("write alpha.rs");
    std::fs::write(
        root.join("src/gamma.py"),
        "def gamma(x):\n    delta = x * 2\n    return delta\n\n\ndef epsilon():\n    return gamma(21)\n",
    )
    .expect("write gamma.py");
}

/// Run the stats probe against the real engine with a given tier env. Returns
/// the emitted `{ indexed_files, trigrams, words, memory_bytes, warmed }`
/// envelope.
async fn run_stats_probe(
    project_root: &str,
    tier_env: Option<&str>,
    session_warm: Option<&str>,
    wait_for_warm: bool,
) -> Value {
    std::env::set_var("HARN_PROJECT_ROOT", project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));
    match tier_env {
        Some(value) => std::env::set_var(BURIN_EVAL_CAPABILITY_TIER_ENV, value),
        None => std::env::remove_var(BURIN_EVAL_CAPABILITY_TIER_ENV),
    }
    match session_warm {
        Some(value) => std::env::set_var(BURIN_CODE_INDEX_SESSION_WARM_ENV, value),
        None => std::env::remove_var(BURIN_CODE_INDEX_SESSION_WARM_ENV),
    }

    let (envelope, _) = run_engine_probe(
        project_root,
        &format!("const wait_for_warm = {wait_for_warm}\n{PROBE_PIPELINE}"),
        "probe code-index stats",
        Duration::from_secs(60),
    )
    .await;
    envelope
}

/// Cold-start measurement lane: session warm OFF and no T1 sync warm. The
/// probe's first stats read sees an empty/cold index.
#[tokio::test(flavor = "multi_thread")]
async fn t0_with_session_warm_disabled_keeps_index_cold() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    write_fixture_tree(temp.path());
    let project_root = temp.path().to_string_lossy().into_owned();

    let result = run_stats_probe(&project_root, None, Some("0"), false).await;
    assert_eq!(
        result["warmed"],
        Value::Bool(false),
        "session-warm=0 must NOT pre-warm — the first stats read must see a cold index (got {result})",
    );
    assert_eq!(
        result["indexed_files"],
        Value::from(0),
        "cold index must report zero indexed files before the agent's own rebuild (got {result})",
    );
}

/// Product default: session warm restores/builds in the background. Observe
/// readiness in one session without starting another warm or requiring T1.
#[tokio::test(flavor = "multi_thread")]
async fn session_warm_default_populates_index_without_t1() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    write_fixture_tree(temp.path());
    let project_root = temp.path().to_string_lossy().into_owned();

    let result = run_stats_probe(&project_root, None, None, true).await;
    assert_eq!(
        result["indexed_files"],
        Value::from(2),
        "session warm did not populate the index (got {result})",
    );
    assert_eq!(
        result["warmed"],
        Value::Bool(true),
        "default session warm must leave a live index (got {result})",
    );
}

/// Snapshot restore path: a prior warm's snapshot is restored by the next
/// session's background flight, without making configure wait on disk work.
#[tokio::test(flavor = "multi_thread")]
async fn session_warm_restores_snapshot_on_next_session() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    write_fixture_tree(temp.path());
    let project_root = temp.path().to_string_lossy().into_owned();

    // Seed through the real engine, then observe publication. The shared index
    // becomes live before the background flight atomically writes its snapshot.
    let seeded = run_stats_probe(&project_root, None, None, true).await;
    assert_eq!(seeded["indexed_files"], Value::from(2));
    let snapshot_path = CodeIndexSnapshot::path_for(temp.path());
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while !snapshot_path.exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "seed warm did not persist in time (last={seeded})"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut snapshot = CodeIndexSnapshot::load(temp.path())
        .expect("load published snapshot")
        .expect("session warm must publish a usable snapshot");
    assert_eq!(snapshot.meta.file_count, 2);
    // A cold rebuild of these same files also returns two. Mark the persisted
    // state so the following session must actually restore it to pass.
    snapshot.meta.indexed_at_ms = 1;
    snapshot.save(temp.path()).expect("mark published snapshot");

    // Harn's owning warm contract restores off the caller thread. A cold first
    // read is allowed; bounded readiness in this same session is required.
    let restored = run_stats_probe(&project_root, None, None, true).await;
    assert_eq!(
        restored["indexed_files"],
        Value::from(2),
        "snapshot restore must make this session's index live (got {restored})",
    );
    assert_eq!(restored["warmed"], Value::Bool(true));
    assert_eq!(restored["restored_snapshot_marker"], Value::Bool(true));

    std::fs::remove_file(&snapshot_path).expect("remove snapshot for cold control");
    let rebuilt = run_stats_probe(&project_root, None, None, true).await;
    assert_eq!(rebuilt["indexed_files"], Value::from(2));
    assert_eq!(rebuilt["warmed"], Value::Bool(true));
    assert_eq!(rebuilt["restored_snapshot_marker"], Value::Bool(false));
}

/// T1: the configurator pre-warms the shared code index synchronously, so the
/// probe's FIRST stats read — before it does anything else — already sees a
/// populated index.
#[tokio::test(flavor = "multi_thread")]
async fn t1_warms_the_index_visible_on_first_query() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    write_fixture_tree(temp.path());
    let project_root = temp.path().to_string_lossy().into_owned();

    let result = run_stats_probe(&project_root, Some("t1"), Some("0"), false).await;
    assert_eq!(
        result["warmed"],
        Value::Bool(true),
        "t1 must pre-warm — the first stats read must see a built index (got {result})",
    );
    assert_eq!(
        result["indexed_files"],
        Value::from(2),
        "t1 must index the two frozen fixture files BEFORE the first query (got {result})",
    );
}

/// Determinism gate: two t1 warms over the same frozen tree produce
/// byte-identical deterministic stats (the timestamp-free fields). The
/// agent-visible payload is a pure function of the fixture tree.
#[tokio::test(flavor = "multi_thread")]
async fn t1_warm_is_deterministic_across_runs() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    write_fixture_tree(temp.path());
    let project_root = temp.path().to_string_lossy().into_owned();

    let first = run_stats_probe(&project_root, Some("t1"), Some("0"), false).await;
    let second = run_stats_probe(&project_root, Some("t1"), Some("0"), false).await;

    // The emitted envelope is already timestamp-free (`warmed` collapses the one
    // timestamp to a bool), so a whole-payload equality IS the determinism gate.
    assert_eq!(
        first, second,
        "two t1 warms over the same frozen tree must be byte-identical (det gate): {first} vs {second}",
    );
    assert_eq!(
        first["indexed_files"],
        Value::from(2),
        "sanity: the determinism gate must compare a real (non-empty) warm (got {first})",
    );
}

/// The env contract: parsing is case-insensitive, opt-in, and any unknown /
/// missing value falls back to the no-op T0.
#[test]
fn capability_tier_env_parsing_is_opt_in() {
    assert_eq!(CapabilityTier::parse("t0"), CapabilityTier::T0);
    assert_eq!(CapabilityTier::parse("t1"), CapabilityTier::T1);
    assert_eq!(CapabilityTier::parse("T1"), CapabilityTier::T1);
    assert_eq!(CapabilityTier::parse(" t2 "), CapabilityTier::T2);
    assert_eq!(CapabilityTier::parse(""), CapabilityTier::T0);
    assert_eq!(CapabilityTier::parse("garbage"), CapabilityTier::T0);
    assert_eq!(CapabilityTier::default(), CapabilityTier::T0);
}
