//! Regression probe for the `rules`/`lint` host wiring (scan_workspace +
//! rules codemods, broken in BOTH the headless eval host and the interactive
//! `burin` TUI since the #1381 in-process flip).
//!
//! ROOT CAUSE: `BurinAcpRuntimeConfigurator::configure` (engine/src/lib.rs)
//! called `harn_hostlib::install_default(vm)` but NEVER
//! `harn_rules_hostlib::install(vm)`. The `rules` capability lives in its own
//! crate (it depends on `harn-rules`, which depends on `harn-hostlib`, so it
//! can't ship inside `install_default`). With the `hostlib_rules_search` /
//! `hostlib_rules_report` builtins unregistered, VM dispatch falls THROUGH to a
//! `builtin_call` JSON-RPC host request — and no host responder
//! (`BurinHostResponder` / `LocalHostResponder`) has a `builtin_call` arm, so
//! the call returns JSON-RPC `-32601 "host method 'builtin_call' not
//! implemented"`. The agent then misreads the error-poisoned "0 matches" as
//! "the symbol doesn't exist".
//!
//! This test drives the REAL in-process engine (`ChannelTransport`) — the exact
//! seam the interactive TUI and the headless eval host share — with a tiny
//! pipeline that runs `rules_search` from `std/rules` over a frozen inline
//! buffer (the proven-good `find-calls` example from harn's own conformance
//! suite). It asserts the call round-trips REAL matches with NO
//! `builtin_call` / `-32601` error.

use std::time::Duration;

use serde_json::Value;
use tokio::sync::Mutex;

mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::{run_engine_probe, EnvGuard};

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const HARN_ENV_VARS: [&str; 2] = ["HARN_PROJECT_ROOT", "HARN_STATE_DIR"];

/// A self-contained probe that runs the `std/rules` search helper (which wraps
/// the `hostlib_rules_search` builtin) over a FROZEN inline buffer. The rule +
/// source are the proven-good `find-calls` example from harn's conformance
/// suite (`$FN()` over `foo();\nbar();\n` → exactly two matches `foo`/`bar`).
/// A pure function of the fixture: no disk, no timestamps, deterministic.
const PROBE_PIPELINE: &str = r#"
import { rules_search } from "std/rules"

fn main(harness: Harness) {
  const finder = "id = \"find-calls\"\nlanguage = \"typescript\"\n[rule]\npattern = \"$FN()\"\n"
  const src = "foo();\nbar();\n"
  const r = rules_search(harness.rules, {rule: finder, source: src, language: "typescript"})
  const first = if r.match_count > 0 {
    r.matches[0].captures.FN
  } else {
    ""
  }
  const envelope = json_stringify({ok: r.ok, match_count: r.match_count, first: first})
  harness.runtime.emit_response({text: envelope})
  return envelope
}
"#;

/// Run the probe pipeline against the real engine and return the emitted
/// `{ ok, match_count, first }` envelope. Panics (failing the test) if the
/// prompt errors — in particular the `builtin_call` / `-32601` fall-through
/// that proves the rules capability is unregistered.
async fn run_rules_probe(project_root: &str) -> (Value, Vec<String>) {
    std::env::set_var("HARN_PROJECT_ROOT", project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));
    run_engine_probe(
        project_root,
        PROBE_PIPELINE,
        "probe the rules host wiring",
        Duration::from_secs(60),
    )
    .await
}

/// The host `rules` capability must be registered: a `rules_search` over a
/// frozen inline buffer round-trips REAL matches, with zero `builtin_call` /
/// `-32601` fall-through. This is the flat correctness gate for both the
/// headless eval host and the interactive TUI.
#[tokio::test(flavor = "multi_thread")]
async fn rules_search_round_trips_matches_with_no_builtin_call_fallthrough() {
    let _env = ENV_LOCK.lock().await;
    let _guard = EnvGuard::new(&HARN_ENV_VARS);

    let temp = tempfile::TempDir::new().expect("temp project");
    let project_root = temp.path().to_string_lossy().into_owned();

    let (result, host_methods) = run_rules_probe(&project_root).await;
    assert!(
        !host_methods.iter().any(|method| method == "builtin_call"),
        "VM dispatch fell through to a `builtin_call` host request — the `rules` \
         capability is unregistered (the #1381 regression): {:?}",
        host_methods,
    );

    assert_eq!(
        result["ok"],
        Value::Bool(true),
        "rules_search must report ok=true (host capability wired), got {result}",
    );
    assert_eq!(
        result["match_count"],
        Value::from(2),
        "the `$FN()` rule must find exactly two calls (foo, bar) — a populated, \
         non-error-poisoned result, got {result}",
    );
    assert_eq!(
        result["first"],
        Value::String("foo".to_string()),
        "the first match must bind the captured metavar (real round-trip, not a \
         degraded empty payload), got {result}",
    );
}
