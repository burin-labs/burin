//! Regression proof for the 2026-08-01 shared-session-store CI incident.
//!
//! Burin keeps user-scoped agent context (learned memories) in a Harn session
//! store under `BURIN_HOME/agent-context/.harn/session-store.sqlite`. That root
//! is per-user, not per-project and not per-Harn-version, so on a self-hosted
//! runner it is shared by every burin-code lane the runner executes. The store
//! is schema-versioned and Harn correctly refuses to open a database newer than
//! the running binary supports. When a lane linking a newer Harn migrated the
//! shared store forward, every older-pinned lane afterwards died with
//!
//!   session/prompt error [-32000]: Runtime error: session_store: backend
//!   error: SQLite schema session_store version 5 is newer than supported
//!   version 2
//!
//! and five of seven open PRs went red on the same check.
//!
//! Two invariants are proved here, in one run:
//!
//!   1. HERMETICITY — the store the agent turn opens lives under the test's own
//!      `BURIN_HOME`, not the machine's `~/.burin`. This is proved by effect
//!      rather than by the file's existence: the poison below is applied only
//!      to the store under this test's home, so the degradation in (2) can only
//!      fire if that is the store the turn actually opened. A turn that reached
//!      `~/.burin` instead would sail past an untouched database and never warn.
//!   2. SURVIVAL — with that store advanced past what this binary's Harn
//!      supports, the agent turn still completes, and it does so by degrading
//!      rather than by anything repairing the store underneath it.
//!
//! The degradation logs one `AGENT_CONTEXT_STORE` line via `harness.obs.log_warn`.
//! The regression proves that warning reaches the headless envelope as a
//! structured session log, so eval and tooling can inspect the degradation.
//!
//! The poisoned version is computed as `supported + 1` rather than hard-coded to
//! 5. Two Harn repins are in flight; a literal 5 would silently stop testing
//! anything the moment Burin pins a Harn whose schema is 5.

mod common;

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use harn_session_store::SqliteSessionStore;

/// The task every fixture in this file runs. The judge mock derives its
/// acceptance-row id from this exact string, so the two must not drift.
const FIXTURE_TASK: &str = "Say hello.";

use common::{
    bundled_pipelines_dir, init_seed_repo, user_agent_context_store, with_hermetic_burin_home,
    write_provider_catalog_with_tool_support,
};

const SESSION_STORE_SCHEMA: &str = "session_store";
// Locally there is no wall-clock ceiling. It used to be a flat 90s, sized in
// 2026-08-24 against a ~45s healthy baseline, and this Mac outgrew it: the same
// correct turn measures 84s alone and 139s while other lanes compile, so the
// constant failed runs whose behaviour was right. Raising it was not an option
// either, because the stall it guarded against lands near 108s and a looser
// number stops separating a stall from a slow healthy run.
//
// The property the ceiling was proxying for is already measured directly. The
// run carries a 60s inactivity watchdog, which meters silence between frames
// rather than total wall time, and the incident this guarded (an MCP plateau
// before the first model request, #6806) is frameless and therefore visible to
// it — that fix's own verification is phrased against this same watchdog. A
// tripped watchdog ends the turn without a response, so the `llm_call_attempts`
// and "Done." assertions below fail on it; removing the wall clock does not
// leave this test asserting nothing.
//
// Known limit, stated rather than discovered later: the watchdog is suppressed
// while a tool call is outstanding, by design, because a running tool emits no
// frames. A stall there falls to the 180s wall clock the run is launched with,
// under `wall_clock_timeout`. That is a different class from the one this
// ceiling guarded, and it is still caught, just later.

/// The ceiling CI must use, injected from the budget registry and keyed on the
/// runner class the ladder resolved.
///
/// A single wall-clock number cannot serve both ends of that ladder. Measured
/// 2026-09-06 with a mock model, so with no network inside the window, this
/// turn takes 19.9 to 25.3 seconds on the paid 16-vCPU class over 30 runs and
/// 46.5 to 119.3 seconds on a slower self-hosted runner over 5. The flat 90 was a real alarm on
/// the first and a coin flip on the second, and it failed two pull requests
/// this morning whose diffs never touched this file.
///
/// In CI the value is required, not defaulted. Falling back to a local number
/// when the registry projection goes missing is the failure this whole change
/// exists to stop: the assertion would keep passing and would no longer be
/// measuring what it claims.
const PROMPT_LIVENESS_ENV: &str = "BURIN_PROMPT_LIVENESS_DEADLINE_SECONDS";

fn prompt_liveness_deadline() -> Option<Duration> {
    match std::env::var(PROMPT_LIVENESS_ENV) {
        Ok(raw) => {
            let seconds = raw.trim().parse::<u64>().unwrap_or_else(|error| {
                panic!(
                    "{PROMPT_LIVENESS_ENV} must be whole seconds from the budget registry, got {raw:?}: {error}"
                )
            });
            assert!(
                seconds > 0,
                "{PROMPT_LIVENESS_ENV} must be a positive ceiling, got {seconds}"
            );
            Some(Duration::from_secs(seconds))
        }
        // No wall-clock ceiling off CI. The watchdog is the instrument; see the
        // note above the removed constant.
        Err(_) if std::env::var_os("CI").is_none() => None,
        Err(error) => panic!(
            "{PROMPT_LIVENESS_ENV} is unset in CI ({error}). The ceiling is keyed on \
             BURIN_RUNNER_TIER in ci.yml and sourced from critical_path_capacity in \
             scripts/ci-policy.toml; a missing row must refuse rather than silently \
             fall back to no ceiling at all, which would assert nothing about this runner."
        ),
    }
}
const AMBIENT_MCP_SERVER: &str = "ambient-must-not-load";
const STALLING_MCP_SERVER: &str = "stall-before-the-first-model-call";

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, false, "native")
}

/// A mock model that declares done immediately. The context assembly that opens
/// the store runs before the first turn, so the model never has to act.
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
    // The completion judge runs before the sentinel is accepted. Scope its
    // response separately so it cannot be mistaken for an actor turn; this
    // test owns store isolation rather than completion policy.
    let completion = common::completion_judge_done_mock("The requested greeting was returned.");
    std::fs::write(
        &path,
        format!("{header}\n{auxiliary}\n{done}\n{completion}\n"),
    )
    .unwrap();
    path
}

fn write_completion_policy_overlay(dir: &Path) -> PathBuf {
    let path = dir.join("flags.local.json");
    std::fs::write(&path, json!({}).to_string()).unwrap();
    path
}

struct Run {
    stdout: String,
    stderr: String,
    code: i32,
    elapsed: Duration,
}

impl Run {
    /// Assert the run produced a result at all, before anything reads its
    /// shape.
    ///
    /// Every "the run did not finish" failure of this test used to surface
    /// through `json()` below as a parse error on empty stdout, which printed
    /// neither the exit code nor stderr and sent the reader looking for a
    /// serialization bug (#6505). Liveness is the first thing to assert and the
    /// first thing to report.
    fn assert_completed(&self, label: &str) {
        assert_eq!(
            self.code, 0,
            "{label} run exited {}\nstdout: {}\nstderr: {}",
            self.code, self.stdout, self.stderr
        );
    }

    fn json(&self) -> Value {
        serde_json::from_str(&self.stdout).unwrap_or_else(|error| {
            panic!(
                "headless stdout was not JSON ({error})\nexit code: {}\nstdout: {}\nstderr: {}",
                self.code, self.stdout, self.stderr
            )
        })
    }

    fn error_text(&self) -> String {
        self.json()
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string()
    }

    /// Prove the canonical turn crossed the pre-model boundary and reached the
    /// replay fixture promptly. Eventual process success is not a liveness
    /// signal: the incident commonly passed after a 63-80 second MCP plateau.
    fn assert_mock_reached_promptly(&self, label: &str) {
        let value = self.json();
        let attempts = value["usage"]["llm_call_attempts"].as_u64().unwrap_or(0);
        assert!(
            attempts > 0,
            "{label} never reached the mock model: elapsed={:?} stdout={} stderr={}",
            self.elapsed,
            self.stdout,
            self.stderr
        );
        eprintln!(
            "CONTEXT_STORE_LIVENESS label={label} elapsed_ms={} llm_attempts={attempts}",
            self.elapsed.as_millis()
        );
        assert!(
            value["assistant_text"]
                .as_str()
                .is_some_and(|text| text.contains("Done.")),
            "{label} did not consume the done fixture: stdout={} stderr={}",
            self.stdout,
            self.stderr
        );
        let deadline = prompt_liveness_deadline();
        // Report the measurement and the ceiling that applied, so a reader of a
        // red can tell a slow runner from a stalled turn without going to the
        // workflow to find out which number applied. `none` is a real state,
        // not a missing read: off CI the watchdog owns liveness and no
        // wall-clock number is asserted.
        let tier = std::env::var("BURIN_RUNNER_TIER").unwrap_or_else(|_| "local".to_string());
        println!(
            "CONTEXT_STORE_LIVENESS_CEILING tier={tier} deadline_s={} source={}",
            deadline
                .map(|deadline| deadline.as_secs().to_string())
                .unwrap_or_else(|| "none".to_string()),
            if deadline.is_some() {
                "budget-registry"
            } else {
                "inactivity-watchdog"
            }
        );
        if let Some(deadline) = deadline {
            assert!(
                self.elapsed < deadline,
                "{label} reached the model but exceeded the {:?} prompt liveness ceiling for tier {tier}: elapsed={:?} stdout={} stderr={}",
                deadline,
                self.elapsed,
                self.stdout,
                self.stderr
            );
        }
        assert!(
            !self.stderr.contains(AMBIENT_MCP_SERVER),
            "{label} leaked the caller's MCP config into a hermetic test: stderr={}",
            self.stderr
        );
    }
}

/// The point of #6505: a run that produced nothing must report the exit code
/// and stderr it captured, not a JSON parse error about empty stdout.
#[test]
fn a_run_that_produced_nothing_reports_its_exit_code_and_stderr() {
    let died = Run {
        stdout: String::new(),
        stderr: "harn: inactivity timeout".to_string(),
        code: 1,
        elapsed: Duration::from_secs(60),
    };

    let panic = std::panic::catch_unwind(|| died.assert_completed("poisoned-store"))
        .expect_err("a dead run must fail the test");
    let message = panic.downcast_ref::<String>().cloned().unwrap_or_else(|| {
        panic
            .downcast_ref::<&str>()
            .copied()
            .unwrap_or("")
            .to_string()
    });

    assert!(message.contains("exited 1"), "{message}");
    assert!(message.contains("harn: inactivity timeout"), "{message}");
    assert!(
        !message.contains("was not JSON"),
        "liveness must not surface as a parse error: {message}"
    );
}

/// Inject a frameless stall where the plateau this test guards against happens:
/// pre-model MCP setup. The server is a real sleeping process, so the child
/// genuinely goes quiet rather than being told to pretend.
fn run_agent_with_stalling_mcp_server(
    project: &Path,
    catalog: &Path,
    mock: &Path,
    flags: &Path,
    inactivity_secs: &str,
) -> Run {
    run_agent_configured(
        project,
        catalog,
        mock,
        flags,
        inactivity_secs,
        Some(STALLING_MCP_SERVER),
    )
}

fn run_agent(project: &Path, catalog: &Path, mock: &Path, flags: &Path) -> Run {
    run_agent_configured(
        project,
        catalog,
        mock,
        flags,
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        None,
    )
}

fn run_agent_configured(
    project: &Path,
    catalog: &Path,
    mock: &Path,
    flags: &Path,
    inactivity_secs: &str,
    stalling_mcp_server: Option<&str>,
) -> Run {
    let process_lane = common::acquire_headless_process_lane();
    let mut command = Command::new(env!("CARGO_BIN_EXE_burin"));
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
            inactivity_secs,
        ])
        .arg("--llm-mock")
        .arg(mock)
        .args(["--task", FIXTURE_TASK])
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("BURIN_FLAGS_LOCAL_FILE", flags)
        .env("BURIN_AGENT_SURFACE", "headless");
    // Seed a caller-global MCP config that must not cross the shared hermetic
    // boundary. The server is deliberately invalid but lazy: if admitted,
    // Harn names it during pre-model MCP setup without requiring network or a
    // long sleep to make the falsifier fire.
    let ambient_config = project.join("ambient-config");
    std::fs::create_dir_all(&ambient_config).unwrap();
    std::fs::write(
        ambient_config.join("mcp.json"),
        json!({
            "mcpServers": {
                (AMBIENT_MCP_SERVER): {
                    "command": "ambient-command-that-must-never-run",
                    "args": []
                }
            }
        })
        .to_string(),
    )
    .unwrap();
    command.env("BURIN_TUI_CONFIG_DIR", ambient_config);
    let home = with_hermetic_burin_home(&mut command, project);
    let _ = home;
    if let Some(name) = stalling_mcp_server {
        // Written into the hermetic home, because that is the config directory
        // the child actually reads; the ambient one above is deliberately not
        // crossed. A sleeping process is the stall: no frames, no network, no
        // cooperation from the code under test.
        let home = common::provision_hermetic_burin_home(project);
        std::fs::write(
            home.join("mcp.json"),
            json!({
                "mcpServers": {
                    name: { "command": "/bin/sleep", "args": ["20"] }
                }
            })
            .to_string(),
        )
        .unwrap();
    }
    process_lane.apply_isolation(&mut command);
    let started = Instant::now();
    let output = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .expect("spawn burin headless");
    Run {
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        code: output.status.code().unwrap_or(-1),
        elapsed: started.elapsed(),
    }
}

/// Read the stored schema version for `session_store`.
fn stored_schema_version(store: &Path) -> i64 {
    let connection = rusqlite::Connection::open(store).expect("open session store");
    connection
        .query_row(
            "SELECT version FROM _harn_sqlite_schema_versions WHERE name = ?1",
            [SESSION_STORE_SCHEMA],
            |row| row.get(0),
        )
        .expect("session_store schema marker")
}

/// Advance the store one version past what this binary's Harn supports.
fn poison_to_newer_schema(store: &Path) -> (i64, i64) {
    let supported = stored_schema_version(store);
    let poisoned = supported + 1;
    let connection = rusqlite::Connection::open(store).expect("open session store");
    connection
        .execute(
            "UPDATE _harn_sqlite_schema_versions SET version = ?1 WHERE name = ?2",
            rusqlite::params![poisoned, SESSION_STORE_SCHEMA],
        )
        .expect("advance schema marker");
    drop(connection);
    (supported, poisoned)
}

#[test]
fn agent_turn_survives_a_user_store_written_by_a_newer_harn() {
    let parent = tempfile::tempdir().unwrap();
    let project = parent.path().join("checkout");
    init_seed_repo(&project);
    let catalog = write_provider_catalog(&project);
    let mock = write_done_mock(&project);
    let flags = write_completion_policy_overlay(&project);

    // BASELINE. The first run must succeed on a clean store.
    let baseline = run_agent(&project, &catalog, &mock, &flags);
    baseline.assert_completed("baseline");
    baseline.assert_mock_reached_promptly("baseline");
    let store = user_agent_context_store(&project);

    // MATERIALIZE. Harn v0.10.112 made the agent-context read path non-creating:
    // `open_existing_canonical_store` went from `open_store(..).map(Some)` to
    // `open_read_store(..)`, which returns `None` rather than creating. A turn
    // that only reads therefore leaves no file behind, so asserting the baseline
    // produced one stopped measuring hermeticity and started measuring whether
    // Harn creates stores eagerly.
    //
    // Create it through Harn's own opener instead. That keeps the schema marker
    // authentic — a hand-built SQLite file would not carry one, and the poison
    // below would be poisoning a fiction.
    SqliteSessionStore::open(&store).expect("create the user agent-context store");
    assert!(
        store.is_file(),
        "the user store must exist under the test's BURIN_HOME before poisoning; expected {store:?}"
    );

    // POISON. Advance the marker past this binary's supported version and prove
    // the mutation landed. A falsifier that did not actually change the file
    // would make the run below pass for the wrong reason.
    let (supported, poisoned) = poison_to_newer_schema(&store);
    assert_eq!(
        stored_schema_version(&store),
        poisoned,
        "the poisoned schema version must be on disk before the second run"
    );
    assert!(
        poisoned > supported,
        "poisoned version {poisoned} must exceed supported {supported}"
    );

    // SURVIVAL. This is the incident. Before the agent-context store gained an
    // owning seam, this run died with
    // `session_store: backend error: SQLite schema session_store version N is
    // newer than supported version M`.
    let poisoned_run = run_agent(&project, &catalog, &mock, &flags);
    poisoned_run.assert_completed("poisoned-store");
    poisoned_run.assert_mock_reached_promptly("poisoned-store");
    let error = poisoned_run.error_text();
    assert!(
        !error.contains("session_store"),
        "a store written by a newer Harn must not surface as a turn error: {error}"
    );
    let poisoned_value = poisoned_run.json();
    // The negotiated session log must reach the headless envelope, rather
    // than merely appearing somewhere in process output.
    let combined = format!("{}{}", poisoned_run.stdout, poisoned_run.stderr);
    assert!(
        combined.contains("AGENT_CONTEXT_STORE"),
        "recovered store failure must remain observable in headless output: stdout={} stderr={}",
        poisoned_run.stdout,
        poisoned_run.stderr
    );
    let logs = poisoned_value["logs"]
        .as_array()
        .expect("headless logs array");
    assert!(
        logs.iter().any(|event| {
            event["level"] == json!("warn")
                && event["message"]
                    .as_str()
                    .is_some_and(|message| message.contains("AGENT_CONTEXT_STORE"))
        }),
        "headless logs must include the recovered store warning: {logs:?}"
    );

    // The run must have SURVIVED the poisoned store, not been rescued by
    // something rewriting it. If the marker had been reset, migrated, or the
    // file recreated, the assertion above would pass for a reason that has
    // nothing to do with the guard.
    assert_eq!(
        stored_schema_version(&store),
        poisoned,
        "the surviving run must leave the poisoned store alone, not repair it"
    );
}

/// The instrument this test now relies on for liveness, measured rather than
/// assumed.
///
/// Removing the local wall-clock ceiling is only safe if the inactivity
/// watchdog actually catches the stall the ceiling was guarding: a frameless
/// pre-model plateau, which is the shape of #6806. A sleeping MCP server puts
/// a real one there. The assertion names the watchdog's own verdict rather
/// than accepting any failure, because the run also carries a wall clock and a
/// turn killed by that would satisfy a loose assertion while proving the
/// opposite of the claim.
#[test]
fn a_frameless_pre_model_stall_is_caught_by_the_inactivity_watchdog_by_name() {
    let parent = tempfile::tempdir().unwrap();
    let project = parent.path().join("checkout");
    init_seed_repo(&project);
    let catalog = write_provider_catalog(&project);
    let mock = write_done_mock(&project);
    let flags = write_completion_policy_overlay(&project);

    // Five seconds, so the watchdog is unambiguously the first bound to expire:
    // the wall clock in these runs is 180s and the sleeping server holds for
    // 20s, so a turn that ends in single-digit seconds ended on silence. The
    // sleep is only as long as it needs to outlast the watchdog, because the
    // process does not exit until the stalled server does and the test pays
    // that in wall time.
    let stalled = run_agent_with_stalling_mcp_server(&project, &catalog, &mock, &flags, "5");

    let value = stalled.json();
    let reason = value["incomplete_reason"].as_str().unwrap_or_default();
    let turn_ms = value["usage"]["wall_clock_ms"].as_u64().unwrap_or(0);
    let attempts = value["usage"]["llm_call_attempts"].as_u64().unwrap_or(0);
    let host_requests = value["host_requests"].to_string();
    println!(
        "WATCHDOG_PROBE reason={reason} turn_ms={turn_ms} attempts={attempts} \
         process_elapsed_ms={} host_requests={host_requests}",
        stalled.elapsed.as_millis()
    );

    // The watchdog's own verdict, spelled out. Any other terminal reason means
    // something else ended this run and the claim behind removing the ceiling
    // is unproven, even though the run still failed.
    assert_eq!(
        reason, "inactivity_timeout_no_response",
        "the stall did not end under the watchdog's verdict: turn_ms={turn_ms} stdout={} stderr={}",
        stalled.stdout, stalled.stderr
    );

    // It is the pre-model plateau, not a stall somewhere later that happens to
    // look the same: the model was never reached and the last host request is
    // the MCP configuration call #6806 stalled in.
    assert_eq!(attempts, 0, "the run reached the model: {host_requests}");
    assert!(
        host_requests.contains("project.mcp_config"),
        "the stall was not in MCP setup: {host_requests}"
    );

    // Caught well inside the 90s the removed ceiling allowed, measured on the
    // turn's own clock. Deliberately not the process wall clock: the sleeping
    // server keeps the child alive after the turn ends, so the process took
    // 130s for a 120s sleep while the turn was already over at 8s. That gap is the reason
    // the ceiling never was the instrument it looked like — it fired only once
    // the stalled process finally exited.
    assert!(
        turn_ms < 90_000,
        "the watchdog did not end the turn inside the removed ceiling: turn_ms={turn_ms}"
    );
}
