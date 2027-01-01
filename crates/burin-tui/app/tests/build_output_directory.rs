//! Where a confined run's Rust build actually writes, and
//! whether the preflight measures that same place.
//!
//! # Why this file drives the shipped binary
//!
//! The issue measured its failure through `std_command_for`, the seam the
//! build preflight spawns through. The run's own tools spawn through Harn's
//! hostlib process seam, and that seam composes the child's environment
//! differently: it hands a confined child a workspace-local `TMPDIR` and a
//! workspace-local `CARGO_TARGET_DIR` unless the caller set one. Whether an
//! inherited `CARGO_TARGET_DIR` pointing outside the workspace reaches the
//! run's cargo at all is therefore a fact about the whole assembly, and this
//! file asks the assembly instead of a nearby seam with different code.
//!
//! # Reading the observations
//!
//! Every leg reports by writing a file inside the workspace, never by a
//! string in the envelope, so an arm cannot pass on a denial message that
//! happens to contain the word the assertion looked for.

#![cfg(unix)]

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::json;
use tempfile::TempDir;

mod common;

use common::{
    completion_judge_done_mock, mock_header, run_headless_with_env,
    run_headless_with_env_and_control, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};

/// The fixture project, a HOME the fixture owns, and a directory outside
/// every granted root.
///
/// Outside means under a home directory rather than under the temporary root:
/// the default process presets grant the user's temporary tree, so a second
/// `tempdir()` would be inside the ceiling. The home is the fixture's own
/// directory created under the caller's HOME and handed to the child as its
/// HOME, never the caller's HOME itself: wiring the toolchain links below
/// replaces whatever sits at `<home>/.cargo`, and run outside
/// `tui-app-suite.sh` that path was the real `~/.cargo` (bc#9943).
struct Fixture {
    project: TempDir,
    home: TempDir,
    outside: TempDir,
}

impl Fixture {
    fn new() -> Self {
        let caller_home = PathBuf::from(std::env::var_os("HOME").expect("HOME"));
        let home = tempfile::Builder::new()
            .prefix(".burin-8865-home-")
            .tempdir_in(&caller_home)
            .expect("fixture home");
        give_the_home_a_rust_toolchain(&caller_home, home.path());
        let outside = tempfile::Builder::new()
            .prefix(".burin-8865-outside-")
            .tempdir_in(home.path())
            .expect("outside dir");
        Self {
            project: tempfile::Builder::new()
                .prefix("burin-8865-project-")
                .tempdir()
                .expect("project dir"),
            home,
            outside,
        }
    }

    /// Canonical, because the OS mechanism sees the real path.
    fn project_root(&self) -> PathBuf {
        self.project
            .path()
            .canonicalize()
            .expect("canonical project")
    }

    fn home_root(&self) -> PathBuf {
        self.home.path().canonicalize().expect("canonical home")
    }

    fn outside_root(&self) -> PathBuf {
        self.outside
            .path()
            .canonicalize()
            .expect("canonical outside")
    }
}

/// Point the moved home's toolchain directories at the real ones.
///
/// The app suite pins `RUSTUP_HOME` and `CARGO_HOME` to the caller's real
/// values and then moves `HOME`. Harn's process seam does not inherit that
/// pin: `workspace_toolchain_env` sets both names on every confined child from
/// `home_dir()`, which reads the relocated `HOME`, so whatever the suite
/// pinned is overwritten before the child starts. Measured on 2026-09-21 by
/// having the child print its own environment: it reported
/// `RUSTUP_HOME=<suite>/home/.rustup` while the suite had pinned the real one.
/// Harn's own comment there says these keys exist so a child inheriting a
/// relocated environment "still resolves the user's real toolchains", which is
/// the opposite of what deriving them from the relocated home achieves.
/// Filed as harn#8583; this repair goes when that lands.
///
/// So the moved home is given the real toolchain at the path the child will
/// look in.
///
/// The decision is about what the path IS, never about whether something is
/// there. `agent_context_store_isolation` runs a confined child that reaches a
/// rustc toolchain probe, and that child's rustup creates `<suite>/home/.rustup`
/// as an ordinary directory. An existence check reads that as "already wired
/// up", leaves an empty directory nobody populated, and the confined build is
/// then refused when it writes inside it — which is why this suite passed
/// alone and failed whenever that test ran first (bc#9035). A symlink to the
/// pinned home is wired; anything else is not, and is replaced.
///
/// Replacing is safe only because `home` is the fixture's own directory. The
/// caller's HOME is never a target: it is refused outright, and the toolchain
/// the links point at falls back to the caller's `~/.cargo` and `~/.rustup`
/// when the variables are unset, as under a plain `cargo test`.
fn give_the_home_a_rust_toolchain(caller_home: &Path, home: &Path) {
    assert!(
        home != caller_home && home.starts_with(caller_home) && home != Path::new("/"),
        "[8865] refusing to rewire toolchain links in {}, which is not the fixture's own home",
        home.display()
    );
    for (name, pinned) in [("RUSTUP_HOME", ".rustup"), ("CARGO_HOME", ".cargo")] {
        let real = std::env::var_os(name)
            .map(PathBuf::from)
            .unwrap_or_else(|| caller_home.join(pinned));
        let link = home.join(pinned);
        if real == link {
            continue;
        }
        // `read_link` answers what the path is, where `exists` answers only
        // that something is. A link already pointing at the pinned home is the
        // one case that needs nothing done.
        match std::fs::read_link(&link) {
            Ok(target) if target == real => continue,
            Ok(_) => std::fs::remove_file(&link).expect("replace a link to somewhere else"),
            Err(_) if link.is_dir() => {
                std::fs::remove_dir_all(&link).expect("replace a sibling child's toolchain dir")
            }
            Err(_) if link.exists() => {
                std::fs::remove_file(&link).expect("replace a non-link at the toolchain path")
            }
            Err(_) => {}
        }
        std::os::unix::fs::symlink(&real, &link)
            .expect("link the moved home to the real toolchain");
    }
}

/// A dependency-free package, with its lockfile written up front so
/// `--locked --offline` has nothing to resolve.
fn seed_rust_project(root: &Path) {
    std::fs::create_dir_all(root.join("src")).expect("src dir");
    std::fs::write(
        root.join("Cargo.toml"),
        "[package]\nname = \"burin-8865-fixture\"\nversion = \"0.0.0\"\nedition = \"2021\"\n\n[workspace]\n",
    )
    .expect("manifest");
    std::fs::write(root.join("src/main.rs"), "fn main() {}\n").expect("main");
    std::fs::write(
        root.join("Cargo.lock"),
        "# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n\n[[package]]\nname = \"burin-8865-fixture\"\nversion = \"0.0.0\"\n",
    )
    .expect("lockfile");
    // No wrapper, stated in the project's own configuration, so a machine
    // whose user configuration names one cannot decide the case.
    std::fs::create_dir_all(root.join(".cargo")).expect("cargo dir");
    std::fs::write(
        root.join(".cargo/config.toml"),
        "[build]\nrustc-wrapper = \"\"\n",
    )
    .expect("cargo config");
}

fn write_mock(dir: &Path, commands: &[String]) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let mut body = mock_header().to_string();
    body.push('\n');
    body.push_str(
        &json!({
            "id": "auxiliary", "scope": "default", "consume": "sticky",
            "match": "*", "text": "generic"
        })
        .to_string(),
    );
    for (index, command) in commands.iter().enumerate() {
        body.push('\n');
        body.push_str(
            &json!({
                "id": format!("run-{index}"),
                "scope": "agent.main",
                "consume": "once",
                "match": "*",
                // In the foreground, so a slow machine's build still ends before the turn does.
                "tool_calls": [{"name": "run", "arguments": {
                    "command": command, "background": false, "timeout_ms": 50_000
                }}]
            })
            .to_string(),
        );
    }
    body.push('\n');
    body.push_str(
        &json!({
            "id": "finish", "scope": "agent.main", "consume": "sticky",
            "match": "*", "text": "Done.\n\n<done>##DONE##</done>"
        })
        .to_string(),
    );
    body.push('\n');
    body.push_str(&completion_judge_done_mock("The probe turn completed.").to_string());
    body.push('\n');
    std::fs::write(&path, body).expect("write llm mock");
    path
}

/// What one run observed, all of it read off the filesystem.
#[derive(Debug)]
struct Observations {
    /// The `CARGO_TARGET_DIR` and `TMPDIR` the run's child actually held.
    child_env: String,
    /// cargo's own output and exit status, from inside the run.
    build: String,
    envelope: String,
    exit_code: i32,
}

fn run_confined_build(fixture: &Fixture, inherited_target_dir: &Path) -> Observations {
    let project_root = fixture.project_root();
    seed_rust_project(&project_root);
    let catalog = write_provider_catalog_with_tool_support(
        &project_root,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let commands = vec![
        "sh -c 'printf \"CARGO_TARGET_DIR=%s\\nTMPDIR=%s\\nRUSTUP_HOME=%s\\nCARGO_HOME=%s\\nHOME=%s\\n\" \"$CARGO_TARGET_DIR\" \"$TMPDIR\" \"$RUSTUP_HOME\" \"$CARGO_HOME\" \"$HOME\" > env.out'"
            .to_string(),
        "sh -c 'cargo build --offline --locked > build.out 2>&1; echo \"EXIT=$?\" >> build.out'"
            .to_string(),
    ];
    let mock = write_mock(&project_root, &commands);
    let mock_arg = mock.to_string_lossy().into_owned();
    let args: Vec<&str> = vec![
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        &mock_arg,
        "--task",
        "build the fixture",
    ];
    let (stdout, exit_code) = run_headless_with_env(
        &project_root,
        &args,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (
                "CARGO_TARGET_DIR",
                inherited_target_dir.to_string_lossy().into_owned(),
            ),
            ("HOME", fixture.home_root().to_string_lossy().into_owned()),
        ],
    );
    Observations {
        child_env: std::fs::read_to_string(project_root.join("env.out")).unwrap_or_default(),
        build: std::fs::read_to_string(project_root.join("build.out")).unwrap_or_default(),
        envelope: stdout,
        exit_code,
    }
}

fn confinement_unavailable() -> Option<String> {
    match burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default()) {
        burin_tui_engine::SandboxPreflight::Refused { reason, .. } => Some(reason),
        _ => None,
    }
}

/// The `--print-json` envelope, as the one JSON document on stdout.
fn envelope(stdout: &str) -> serde_json::Value {
    serde_json::from_str(stdout.trim())
        .or_else(|_| {
            stdout
                .lines()
                .find_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
                .ok_or(())
        })
        .unwrap_or_else(|_| panic!("[8865] the envelope must be JSON, got {stdout}"))
}

#[test]
fn a_confined_verifier_reports_its_applied_wrapper_separately_from_preflight() {
    use std::os::unix::fs::PermissionsExt;

    if let Some(reason) = confinement_unavailable() {
        burin_tui_util::test_skip::emit_test_skip(
            "a_confined_verifier_reports_its_applied_wrapper_separately_from_preflight",
            "os-sandbox-backend-unavailable",
        );
        eprintln!("confinement unavailable: {reason}");
        return;
    }
    for verify in [true, false] {
        let fixture = Fixture::new();
        let project = fixture.project_root();
        seed_rust_project(&project);
        std::fs::write(project.join("src/main.rs"), "fn main() {}\n#[test]\nfn wrapper_receipt_fixture_reached() { println!(\"WRAPPER_TEST_REACHED\"); assert_eq!(2 + 2, 4); }\n").unwrap();
        let wrapper = project.join("compiler-witness");
        std::fs::write(&wrapper, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$(dirname \"$0\")/wrapper.trace\"\nexec \"$@\"\n").unwrap();
        std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(
            project.join(".cargo/config.toml"),
            format!("[build]\nrustc-wrapper = {:?}\n", wrapper.to_string_lossy()),
        )
        .unwrap();
        std::fs::write(
            project.join(".gitignore"),
            "wrapper.trace\nverifier-target/\n.harn/\n.harn-runs/\n.harn-toolchain-cache/\n",
        )
        .unwrap();
        common::init_seed_repo(&project);
        let catalog = write_provider_catalog_with_tool_support(
            &project,
            "provider-catalog.json",
            true,
            false,
            "native",
        );
        let mut rows = vec![
            mock_header().to_string(),
            json!({"id":"auxiliary", "scope":"default", "consume":"sticky", "match":"*", "text":"generic"}).to_string(),
        ];
        if verify {
            // The second call waits for the first one's check if a slow machine is still at it.
            for id in ["verify", "verify-again"] {
                rows.push(json!({"id":id, "scope":"agent.main", "consume":"once", "match":"*", "tool_calls":[{"name":"verify", "arguments":{}}]}).to_string());
            }
        }
        rows.push(json!({"id":"finish", "scope":"agent.main", "consume":"sticky", "match":"*", "text":"Done.\n\n<done>##DONE##</done>"}).to_string());
        rows.push(completion_judge_done_mock("The fixture turn completed.").to_string());
        let mock = project.join("wrapper-mock.jsonl");
        std::fs::write(&mock, format!("{}\n", rows.join("\n"))).unwrap();
        let (stdout, exit) = run_headless_with_env(
            &project,
            &[
                "--print-json",
                "agent",
                "--model",
                "fixture-fast",
                "--approve",
                "auto",
                "--no-web",
                "--trust-workspace",
                "--sandbox-profile",
                "worktree",
                "--timeout",
                AGENT_TEST_TIMEOUT_SECONDS,
                "--inactivity-timeout",
                AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
                "--llm-mock",
                mock.to_str().unwrap(),
                "--verify-command",
                "cargo test --offline --locked --target-dir verifier-target -- --nocapture",
                "--task",
                "Report the declared verifier result without editing files.",
            ],
            None,
            &[
                (
                    "BURIN_PROVIDER_CATALOG",
                    catalog.to_string_lossy().into_owned(),
                ),
                ("HOME", fixture.home_root().to_string_lossy().into_owned()),
                // Wrapper preservation needs a shell with no unconditional startup file.
                ("HARN_DEFAULT_SHELL", "/bin/sh".to_string()),
            ],
        );
        assert_eq!(exit, 0, "verify={verify}: {stdout}");
        let result = envelope(&stdout);
        assert_eq!(result["completed"], true, "{result}");
        assert_eq!(
            result["sandbox_policy"]["profile"]["effective"],
            "os_hardened"
        );
        assert_eq!(
            result["sandbox_policy"]["profile"]["confinement"],
            "enforced"
        );
        assert_eq!(
            result["sandbox_policy"]["network"]["allow_tcp_loopback"],
            false
        );
        assert_eq!(
            result["build_preflight"]["compiler_cache"]["state"],
            "configuration_preserved"
        );
        let report = &result["compiler_wrapper_applications"];
        assert_eq!(report["capture_finished"], true, "{report}");
        assert_eq!(report["invalid_count"], 0, "{report}");
        assert_eq!(report["omitted_count"], 0, "{report}");
        assert_eq!(report["evidence"], "command_preparation");
        let trace = std::fs::read_to_string(project.join("wrapper.trace"))
            .expect("the real preflight reached the configured wrapper");
        if verify {
            assert!(
                trace
                    .lines()
                    .any(|line| line.contains("--crate-name burin_8865_fixture")
                        && line.contains("verifier-target")),
                "the wrapper never compiled the actual verifier fixture: {trace}\nverifier events: {}\nwrapper applications: {report}",
                result["tool_call_events"]
            );
            assert_eq!(report["state"], "observed", "{report}");
            assert!(report["observed_count"].as_u64().unwrap() > 0, "{report}");
            assert!(
                report["applications"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(
                        |record| record["application"]["decision"]["disposition"] == "kept"
                            && record["application"]["sandbox_profile"]
                                == result["sandbox_policy"]["profile"]["effective"]
                            && record["application"]["program"]
                                .as_str()
                                .is_some_and(|program| !program.is_empty())
                            && record["application"]["decision"]["wrapper"]
                                .as_str()
                                .is_some_and(
                                    |identity| identity.contains(wrapper.to_str().unwrap())
                                )
                    ),
                "the application must name the configured wrapper: {report}"
            );
            let verified = &result["tool_call_events"]
                .as_array()
                .unwrap()
                .iter()
                .rfind(|event| event["tool_name"] == "verify" && event["status"] == "completed")
                .expect("the real verifier completed")["raw_output"];
            assert_eq!(verified["schema"], "harn.agent_tool_handler_result.v2");
            assert_eq!(
                verified["data"]["run_outcome"]["exit_code"], 0,
                "{verified}"
            );
            assert_eq!(
                verified["data"]["test_outcome"]["execution"], "executed",
                "{verified}"
            );
            assert_eq!(verified["data"]["test_outcome"]["passed"], 1, "{verified}");
            assert_eq!(verified["data"]["test_outcome"]["total"], 1, "{verified}");
            eprintln!(
                "WRAPPER_VERIFICATION_RECEIPT {}",
                json!({
                    "applications": report,
                    "sandbox_profile": result["sandbox_policy"]["profile"],
                    "run_outcome": verified["data"]["run_outcome"],
                    "test_outcome": verified["data"]["test_outcome"]
                })
            );
        } else {
            assert!(
                !trace.contains("--crate-name burin_8865_fixture"),
                "{trace}"
            );
            assert_eq!(report["state"], "observed", "{report}");
            assert!(report["observed_count"].as_u64().unwrap() > 0, "{report}");
            assert!(
                report["applications"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(
                        |record| record["application"]["decision"]["disposition"] == "unmeasured"
                            && record["application"]["decision"]["wrapper"].is_null()
                    ),
                "bookkeeping commands must not claim a kept compiler wrapper: {report}"
            );
            assert!(
                result["tool_call_events"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|event| event["tool_name"] != "verify"),
                "the control must not execute verification: {result}"
            );
        }
    }
}

/// Stop the shipped process only after its real compiler probe has started.
fn stop_stalled_preflight(signal: &str, expected_reason: &str) {
    use std::os::unix::fs::PermissionsExt;
    use std::process::Command;

    let fixture = Fixture::new();
    let root = fixture.project_root();
    seed_rust_project(&root);
    let wrapper = root.join("stalled-wrapper");
    std::fs::write(
        &wrapper,
        "#!/bin/sh\ncase \" $* \" in\n*' --crate-name burin_wrapper_probe '*)\nsleep 45 &\nchild=$!\nprintf '%s\\n' \"$$\" \"$child\" > \"$(dirname \"$0\")/probe-pids\"\nwait \"$child\"\n;;\nesac\nexec \"$@\"\n",
    )
    .expect("stalled compiler wrapper");
    std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755))
        .expect("executable wrapper");
    std::fs::write(
        root.join(".cargo/config.toml"),
        format!("[build]\nrustc-wrapper = {:?}\n", wrapper.to_string_lossy()),
    )
    .expect("project compiler wrapper");
    let catalog = write_provider_catalog_with_tool_support(
        &root,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = write_mock(&root, &[]);
    let mock_arg = mock.to_string_lossy().into_owned();
    let args = [
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--sandbox-profile",
        "unrestricted",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        &mock_arg,
        "--task",
        "build the fixture",
    ];
    let state = |pid: u32| {
        Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "stat="])
            .output()
            .expect("read process state")
    };
    let own = state(std::process::id());
    assert!(
        own.status.success() && !own.stdout.is_empty(),
        "process census must see the test"
    );
    let mut reached = false;
    let mut sent = false;
    let mut stopped_at = None;
    let (stdout, _) = run_headless_with_env_and_control(
        &root,
        &args,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            ("HOME", fixture.home_root().to_string_lossy().into_owned()),
        ],
        |child| {
            let deadline = Instant::now() + Duration::from_secs(20);
            while Instant::now() < deadline {
                if root.join("probe-pids").exists() {
                    reached = true;
                    break;
                }
                if child.try_wait().expect("inspect product child").is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            stopped_at = Some(Instant::now());
            sent = Command::new("kill")
                .args(["-s", signal, &child.id().to_string()])
                .status()
                .expect("signal owned product child")
                .success();
        },
    );
    assert!(
        reached && sent,
        "real probe must run before a real {signal}: {stdout}"
    );
    assert!(
        stopped_at.unwrap().elapsed() < Duration::from_secs(15),
        "stop exceeded its grace"
    );
    let result = envelope(&stdout);
    assert_eq!(result["incomplete_reason"], expected_reason, "{result}");
    assert_eq!(
        result["usage"]["llm_calls"], 0,
        "stopped preparation must not reach the model: {result}"
    );
    assert_eq!(
        result["build_preflight"]["compiler_wrapper"]["state"], "unmeasured",
        "{result}"
    );
    let pids = std::fs::read_to_string(root.join("probe-pids")).expect("probe process identities");
    assert_eq!(
        pids.lines().count(),
        2,
        "parent and sleep child must be measured"
    );
    for pid in pids.lines() {
        let observed = state(pid.parse().expect("positive process identity"));
        assert!(
            matches!(observed.status.code(), Some(0 | 1)),
            "process census failed"
        );
        let text = String::from_utf8_lossy(&observed.stdout);
        assert!(
            text.trim().is_empty() || text.trim_start().starts_with('Z'),
            "descendant {pid} survived: {text}"
        );
    }
}

#[test]
fn sigint_stops_a_real_preflight_before_any_model_call() {
    stop_stalled_preflight("INT", "interrupted_sigint");
}

#[test]
fn sigterm_stops_a_real_preflight_before_any_model_call() {
    stop_stalled_preflight("TERM", "interrupted_sigterm");
}

/// THE falsifier for bc#8865, in the direction the issue did not measure.
///
/// The issue reported a confined run dying mid-build on an inherited
/// `CARGO_TARGET_DIR` outside the run's roots, measured through the
/// preflight's own spawn seam. On the product path the run's child does not
/// hold that directory at all: Harn's process seam hands it a
/// workspace-local one, and the build succeeds. So the run must NOT be
/// refused over the inherited value, and the preflight's report must name
/// the directory the child actually used — the same string, read from the
/// child's own environment, so the preflight and the run are proven to be
/// measuring one place.
///
/// Falsifier: point the preflight's build at the inherited directory instead
/// of the child's environment, and this run is refused before it starts.
#[test]
fn a_confined_run_builds_where_the_preflight_measured() {
    if let Some(reason) = confinement_unavailable() {
        burin_tui_util::test_skip::emit_test_skip(
            "a_confined_run_builds_where_the_preflight_measured",
            "os-sandbox-backend-unavailable",
        );
        eprintln!("[8865] SKIPPED: this host cannot install OS confinement. {reason}");
        return;
    }
    let caller_cargo = caller_toolchain_state(".cargo");
    let caller_rustup = caller_toolchain_state(".rustup");
    let fixture = Fixture::new();
    let outside_target = fixture.outside_root().join("target");
    let observed = run_confined_build(&fixture, &outside_target);
    eprintln!(
        "[8865] exit={} child_env=<<{}>> build=<<{}>>",
        observed.exit_code, observed.child_env, observed.build
    );

    assert!(
        observed.build.contains("EXIT=0"),
        "[8865] the confined build must succeed with an inherited CARGO_TARGET_DIR outside \
         the workspace; cargo said: {} envelope={}",
        observed.build,
        observed.envelope
    );
    let child_target = observed
        .child_env
        .lines()
        .find_map(|line| line.strip_prefix("CARGO_TARGET_DIR="))
        .unwrap_or_else(|| {
            panic!(
                "[8865] the child must report its CARGO_TARGET_DIR, got {}",
                observed.child_env
            )
        });
    assert_ne!(
        child_target,
        outside_target.to_string_lossy(),
        "[8865] the child must not hold the inherited directory outside the workspace"
    );
    let report = &envelope(&observed.envelope)["build_preflight"];
    assert_eq!(
        report["output_directory"]["state"], "writable",
        "[8865] the preflight must have measured the output directory, got {report}"
    );
    assert_eq!(
        report["output_directory"]["directory"], child_target,
        "[8865] the preflight must have measured the directory the child built in, got {report}"
    );
    drop(fixture);
    assert_eq!(
        caller_toolchain_state(".cargo"),
        caller_cargo,
        "[9943] the caller's ~/.cargo must be exactly as it was before the test"
    );
    assert_eq!(
        caller_toolchain_state(".rustup"),
        caller_rustup,
        "[9943] the caller's ~/.rustup must be exactly as it was before the test"
    );
}

/// What the caller's toolchain directory IS: absent, a link and its target,
/// or a real directory and its inode. A replaced directory or a new link
/// changes this even when the contents look the same.
fn caller_toolchain_state(name: &str) -> String {
    let path = PathBuf::from(std::env::var_os("HOME").expect("HOME")).join(name);
    match std::fs::symlink_metadata(&path) {
        Err(_) => "absent".to_string(),
        Ok(meta) if meta.file_type().is_symlink() => {
            format!("link -> {:?}", std::fs::read_link(&path).ok())
        }
        Ok(meta) => {
            use std::os::unix::fs::MetadataExt;
            format!("dir dev={} ino={}", meta.dev(), meta.ino())
        }
    }
}

/// The toolchain wiring refuses the caller's own HOME, so no future call site
/// can point it back at `~/.cargo` (bc#9943). Runs without confinement: the
/// refusal happens before anything is touched.
#[test]
fn the_toolchain_wiring_refuses_the_callers_home() {
    let caller_home = PathBuf::from(std::env::var_os("HOME").expect("HOME"));
    let before = caller_toolchain_state(".cargo");
    let refused =
        std::panic::catch_unwind(|| give_the_home_a_rust_toolchain(&caller_home, &caller_home));
    assert!(
        refused.is_err(),
        "[9943] wiring the caller's own HOME must be refused"
    );
    assert_eq!(
        caller_toolchain_state(".cargo"),
        before,
        "[9943] a refusal must touch nothing"
    );
    let scratch = tempfile::Builder::new()
        .prefix(".burin-9943-home-")
        .tempdir_in(&caller_home)
        .expect("scratch home");
    give_the_home_a_rust_toolchain(&caller_home, scratch.path());
    assert!(
        std::fs::read_link(scratch.path().join(".cargo")).is_ok(),
        "[9943] the fixture's own home receives the toolchain link"
    );
    assert_eq!(
        caller_toolchain_state(".cargo"),
        before,
        "[9943] wiring a fixture home leaves ~/.cargo alone"
    );
}
