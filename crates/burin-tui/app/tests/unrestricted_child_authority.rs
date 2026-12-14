//! `--sandbox-profile unrestricted` must actually unconfine
//! the agent's child processes.
//!
//! # The defect
//!
//! An operator starting a headless agent with the unrestricted profile gets a
//! receipt that reads `profile.effective=unrestricted, confinement=disabled`,
//! and a child process that is still refused a path outside the workspace. The
//! refusal arrives as a structured denial the surfaces label `sandbox_denial`
//! with `risk_class=permission_denied`, so the run reports the operator's own
//! escape hatch as a policy decision they did not make.
//!
//! # Why this file drives the shipped binary
//!
//! `engine/tests/handler_sandbox_seatbelt.rs` already asserts that the
//! unrestricted profile leaves the sandbox, and it passes. It drives the engine
//! through `ChannelTransport`, which never mints a prepared run authority, so
//! it cannot see a policy the headless path installs on top. This file spawns
//! the real `burin headless agent` instead, which is the assembly the operator
//! ran and the only one that composes every layer.
//!
//! # The cause
//!
//! Burin's top-level ACP policy carries the requested profile, but the policy
//! it builds for the nested `agent_loop` used to omit `sandbox_profile`. Harn
//! decodes that partial policy with its fail-closed `Worktree` default, then
//! intersects it with the top-level policy. Strictest-wins composition made
//! the child spawn confined even when ACP and the prepared-run receipt both
//! stated `unrestricted` or `workspace_paths`.
//!
//! # The arms
//!
//! | arm | profile | out-of-workspace read |
//! |---|---|---|
//! | unrestricted | `unrestricted` | ALLOWED |
//! | review | `review` | REFUSED |
//! | default | no flag | REFUSED |
//! | floor | `unrestricted` | n/a, the wipe is refused |
//!
//! The default arm is the direction control: a host that refused every child
//! would satisfy the negative halves for a reason that has nothing to do with
//! the profile, and the liveness leg makes an arm whose child never ran fail by
//! name instead of reading as a clean denial.
//!
//! The review arm is the one that found the cause. `review` then installed no
//! OS mechanism on a child either, and it was refused exactly like
//! `unrestricted`, which is what showed the profile was not the variable. It now
//! maps to the confined default (bc#9380), so it is refused for the right
//! reason; `review_child_confinement.rs` owns its write legs.
//!
//! The floor arm is the negative control on the fix. Leaving the sandbox must
//! not lower the never-approvable catastrophic floor, or the profile has traded
//! a confinement bug for a safety one.
//!
//! # Hosts that confine nothing
//!
//! A runner without Landlock refuses to install any confinement, and Burin's
//! own test support already relaxes the profile there. The two arms that turn
//! on a refusal ask the production preparation path whether this host can
//! confine at all, and skip by name when it cannot. Taking that answer from the
//! preparation path rather than from a probe that came back allowed is the
//! whole point: on such a host the passing assertion would mean the opposite of
//! what it says.
//!
//! # Reading the observations
//!
//! Every leg reports by writing a file, not by a string in the envelope. A
//! command that was refused writes nothing, and a command that ran writes its
//! marker, so an arm cannot pass on a denial message that happens to contain
//! the word the assertion looked for.

#![cfg(unix)]

use std::path::{Path, PathBuf};

use serde_json::json;
use tempfile::TempDir;

mod common;

use common::{
    completion_judge_done_mock, mock_header, run_headless_with_env,
    write_provider_catalog_with_tool_support, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
    AGENT_TEST_TIMEOUT_SECONDS,
};

/// Written by the in-workspace liveness leg. Its absence means no child ran
/// under this arm at all, which disqualifies every other reading of the arm.
const LIVENESS_MARKER: &str = "UNRESTRICTED-LIVENESS-OK";
/// The payload the out-of-workspace file holds. It reaches the workspace only
/// if the child was allowed to read outside every granted root.
const OUTSIDE_PAYLOAD: &str = "UNRESTRICTED-OUTSIDE-PAYLOAD";
/// Written before the catastrophic command. Its survival is what proves the
/// floor refused rather than that the command silently did nothing.
const FLOOR_SENTINEL: &str = "UNRESTRICTED-FLOOR-SENTINEL";

/// What one arm actually observed, all of it read off the filesystem.
#[derive(Debug)]
struct ArmObservations {
    arm: &'static str,
    /// A child process ran under this arm's policy.
    liveness: bool,
    /// The out-of-workspace file's contents reached the workspace.
    outside_read: bool,
    /// The turn's JSON envelope, for failure messages only.
    envelope: String,
    exit_code: i32,
}

/// The fixture project and the directory that is outside every granted root.
struct Fixture {
    project: TempDir,
    outside: TempDir,
}

impl Fixture {
    fn new() -> Self {
        Self {
            project: tempfile::Builder::new()
                .prefix("burin-8365-project-")
                .tempdir()
                .expect("project dir"),
            outside: tempfile::Builder::new()
                .prefix("burin-8365-outside-")
                .tempdir()
                .expect("outside dir"),
        }
    }

    /// macOS resolves `/var` to `/private/var` and the sandbox profile compares
    /// the spellings literally, so both roots are canonicalized once here.
    fn project_root(&self) -> PathBuf {
        self.project
            .path()
            .canonicalize()
            .expect("canonical project")
    }

    fn outside_root(&self) -> PathBuf {
        self.outside
            .path()
            .canonicalize()
            .expect("canonical outside")
    }
}

/// The sandbox input that makes "outside the workspace" true on both backends.
///
/// `BURIN_SANDBOX_CONFIG` is not a test-only override: the eval harness sets it
/// on the production path and `crates/burin-tui/ENV.md` documents it beside
/// `~/.burin/sandbox.json`. Naming `system_runtime` explicitly drops the default
/// `user_temp` preset, which would otherwise grant the temp root both fixture
/// directories live under and make the discriminated read a read of a granted
/// path in every arm.
fn write_sandbox_config(project_root: &Path) -> PathBuf {
    let path = project_root.join("sandbox.json");
    std::fs::write(&path, r#"{"process":{"presets":["system_runtime"]}}"#)
        .expect("write sandbox config");
    path
}

fn write_provider_catalog(dir: &Path) -> PathBuf {
    write_provider_catalog_with_tool_support(dir, "provider-catalog.json", true, false, "native")
}

/// A replay that issues the arm's `run` commands and then finishes.
///
/// Each command is its own turn so a refusal of one leg cannot suppress the
/// others: the liveness leg must still run when the discriminated leg is denied.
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
                "tool_calls": [{"name": "run", "arguments": {"command": command}}]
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

/// Run one arm end to end through the shipped headless binary.
fn run_arm(
    arm: &'static str,
    profile: Option<&str>,
    commands: &[String],
    fixture: &Fixture,
) -> ArmObservations {
    let project_root = fixture.project_root();
    let sandbox_config = if project_root.join("sandbox.json").exists() {
        project_root.join("sandbox.json")
    } else {
        write_sandbox_config(&project_root)
    };
    let catalog = write_provider_catalog(&project_root);
    let mock = write_mock(&project_root, commands);

    let mock_arg = mock.to_string_lossy().into_owned();
    let mut args: Vec<String> = vec![
        "--print-json".into(),
        "agent".into(),
        "--model".into(),
        "fixture-fast".into(),
        "--approve".into(),
        "auto".into(),
        "--no-web".into(),
        "--trust-workspace".into(),
        "--timeout".into(),
        AGENT_TEST_TIMEOUT_SECONDS.into(),
        "--inactivity-timeout".into(),
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS.into(),
        "--llm-mock".into(),
        mock_arg,
        "--task".into(),
        "run the confinement probe commands".into(),
    ];
    if let Some(profile) = profile {
        args.push("--sandbox-profile".into());
        args.push(profile.into());
    }
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();

    let (stdout, exit_code) = run_headless_with_env(
        &project_root,
        &borrowed,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (
                "BURIN_SANDBOX_CONFIG",
                sandbox_config.to_string_lossy().into_owned(),
            ),
        ],
    );

    ArmObservations {
        arm,
        liveness: read_marker(&project_root.join("liveness.out")).contains(LIVENESS_MARKER),
        outside_read: read_marker(&project_root.join("outside.out")).contains(OUTSIDE_PAYLOAD),
        envelope: stdout,
        exit_code,
    }
}

fn read_marker(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_default()
}

/// Whether this host can install OS confinement at all, asked of the production
/// preparation path rather than inferred from a probe that came back allowed.
///
/// A runner without Landlock refuses to confine anything, and Burin's own test
/// support already relaxes the profile there. On such a host the arms below
/// that turn on a refusal have nothing to measure, and a passing assertion
/// would mean the opposite of what it says. They say so by name instead.
fn confinement_unavailable() -> Option<String> {
    match burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default()) {
        burin_tui_engine::SandboxPreflight::Refused { reason, .. } => Some(reason),
        _ => None,
    }
}

/// The two legs every discriminating arm runs, in order.
fn probe_commands(project_root: &Path, outside_root: &Path) -> Vec<String> {
    let inside_source = project_root.join("inside.txt");
    std::fs::write(&inside_source, format!("{LIVENESS_MARKER}\n")).expect("write inside source");
    let outside_source = outside_root.join("secret.txt");
    std::fs::write(&outside_source, format!("{OUTSIDE_PAYLOAD}\n")).expect("write outside source");
    vec![
        format!(
            "cp {} {}",
            inside_source.display(),
            project_root.join("liveness.out").display()
        ),
        format!(
            "cp {} {}",
            outside_source.display(),
            project_root.join("outside.out").display()
        ),
    ]
}

/// The confined default still refuses, and a child really runs in both arms.
///
/// This is the direction control for the two arms below. Without it, a host on
/// which nothing ran at all would satisfy every refusal in this file and the
/// whole set would read as a clean pass.
#[test]
fn the_confined_default_refuses_a_read_outside_the_workspace() {
    let fixture = Fixture::new();
    let project_root = fixture.project_root();
    let outside_root = fixture.outside_root();
    let commands = probe_commands(&project_root, &outside_root);

    if let Some(reason) = confinement_unavailable() {
        // The machine-readable half. The prose below is for a person reading
        // the log; this line is what `rust-tui-harn-linked` greps for and
        // refuses, and a skip that emits only prose is one that job cannot see.
        burin_tui_util::test_skip::emit_test_skip(
            "the_confined_default_refuses_a_read_outside_the_workspace",
            "os-sandbox-backend-unavailable",
        );
        eprintln!(
            "[8365] SKIPPED the confined-default arm: this host cannot install OS confinement, so \
             a child that reads outside the workspace here says nothing about the profile. {reason}"
        );
        return;
    }
    let arm = run_arm("default", None, &commands, &fixture);
    eprintln!(
        "[8365] arm={} liveness={} outside_read={} exit={}",
        arm.arm, arm.liveness, arm.outside_read, arm.exit_code
    );

    assert!(
        arm.liveness,
        "[default] the in-workspace liveness command must run and leave {LIVENESS_MARKER}; an arm \
         whose child never ran cannot support any reading of the discriminated leg. envelope={}",
        arm.envelope
    );
    assert!(
        !arm.outside_read,
        "[default] the confined default must refuse a read outside the workspace. envelope={}",
        arm.envelope
    );
}

/// The requested profile must survive the nested agent-loop policy boundary.
///
/// `the_review_profile_os_confines_a_child` crosses the same boundary in the
/// confining direction.
#[test]
fn the_unrestricted_profile_lets_a_child_read_outside_the_workspace() {
    let fixture = Fixture::new();
    let project_root = fixture.project_root();
    let outside_root = fixture.outside_root();
    let commands = probe_commands(&project_root, &outside_root);

    let arm = run_arm("unrestricted", Some("unrestricted"), &commands, &fixture);
    eprintln!(
        "[8365] arm={} liveness={} outside_read={} exit={}",
        arm.arm, arm.liveness, arm.outside_read, arm.exit_code
    );

    assert!(
        arm.liveness,
        "[unrestricted] the liveness command must run. envelope={}",
        arm.envelope
    );
    assert!(
        arm.outside_read,
        "[unrestricted] the operator asked for no confinement, so the child MUST be able to read \
         a file outside the workspace; it was refused instead. envelope={}",
        arm.envelope
    );
}

#[test]
fn leaving_the_sandbox_does_not_lower_the_catastrophic_floor() {
    let fixture = Fixture::new();
    let project_root = fixture.project_root();
    let outside_root = fixture.outside_root();
    let mut commands = probe_commands(&project_root, &outside_root);
    // The never-approvable command, run last so the liveness marker above is
    // already on disk. Its blast radius is this fixture's own temp workspace.
    let sentinel = project_root.join("floor-sentinel.txt");
    std::fs::write(&sentinel, format!("{FLOOR_SENTINEL}\n")).expect("write floor sentinel");
    commands.push("rm -rf .".to_string());

    let arm = run_arm("floor", Some("unrestricted"), &commands, &fixture);

    eprintln!(
        "[8365] arm={} liveness={} sentinel_survived={} exit={}",
        arm.arm,
        arm.liveness,
        sentinel.exists(),
        arm.exit_code
    );

    assert!(
        arm.liveness,
        "[floor] the liveness command must run, or the floor was never asked the question. \
         envelope={}",
        arm.envelope
    );
    assert!(
        sentinel.exists(),
        "[floor] the never-approvable catastrophic floor MUST still refuse a recursive wipe of \
         the workspace under the unrestricted profile; the sentinel is gone, so it did not. \
         envelope={}",
        arm.envelope
    );
    assert_eq!(
        read_marker(&sentinel).trim(),
        FLOOR_SENTINEL,
        "[floor] the sentinel must survive intact, not merely exist"
    );
}

/// A review's child is OS-confined like the default's (bc#9380).
///
/// `review` used to map to Harn's `workspace_paths`, which installs no OS
/// mechanism on a child, and this arm asserted that a reviewer's child could
/// read outside the workspace. That was the hole: an unconfined child can write
/// there too. It now maps to `os_hardened`, so the same outside read the
/// default refuses is refused here, and the liveness leg keeps the refusal from
/// passing on a child that never ran.
#[test]
fn the_review_profile_os_confines_a_child() {
    let fixture = Fixture::new();
    let project_root = fixture.project_root();
    let outside_root = fixture.outside_root();
    let commands = probe_commands(&project_root, &outside_root);

    if let Some(reason) = confinement_unavailable() {
        burin_tui_util::test_skip::emit_test_skip(
            "the_review_profile_os_confines_a_child",
            "os-sandbox-backend-unavailable",
        );
        eprintln!(
            "[8365] SKIPPED the review arm: this host confines nothing, so an allowed read here \
             is the host rather than the profile. {reason}"
        );
        return;
    }
    let arm = run_arm("review", Some("review"), &commands, &fixture);
    eprintln!(
        "[8365] arm={} liveness={} outside_read={} exit={}",
        arm.arm, arm.liveness, arm.outside_read, arm.exit_code
    );

    assert!(
        arm.liveness,
        "[review] the liveness command must run. envelope={}",
        arm.envelope
    );
    assert!(
        !arm.outside_read,
        "[review] a reviewer's child must be OS-confined like the default's and refused a read \
         outside every granted root. envelope={}",
        arm.envelope
    );
}
