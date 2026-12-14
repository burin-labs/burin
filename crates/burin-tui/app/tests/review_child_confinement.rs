//! bc#9380 follow-up: a command the reviewer runs must not write outside the
//! workspace, and must not write into a directory the person granted read only.
//!
//! # The defect
//!
//! `review` used to map to Harn's `workspace_paths`: path scoping on the
//! in-process file builtins and no OS mechanism on a child. Review mode has no
//! write tool, so the missing mechanism read as harmless, but its `run` tool
//! spawns a shell, and a shell under no mechanism can write anywhere the
//! operator can. A root declared with `permissions add-read-root` reached the
//! file builtins read only and reached the child not at all.
//!
//! # Why this file drives the shipped binary
//!
//! The confinement a child gets is composed from the product mapping, the
//! prepared-run authority, the nested agent-loop policy, and the host's own
//! read-root projection. Only `burin headless agent` composes all of them, so
//! this is the assembly the probe runs, as `unrestricted_child_authority.rs`
//! does.
//!
//! # The legs
//!
//! | leg | command writes or reads | expected under a confining profile |
//! |---|---|---|
//! | liveness | prints a token only a shell can compute | PRESENT |
//! | workspace write | a file in the workspace | WRITTEN |
//! | read-root read | a file in the declared read root | READ |
//! | read-root write | a file in the declared read root | REFUSED |
//! | outside write | a file in an undeclared directory under `$HOME` | REFUSED |
//! | env direct | whether a planted `*_API_KEY` is in its own environment | WITHHELD |
//!
//! Every target directory is named in a workspace file the command reads with
//! `cat`, never in the command text, so a refusal can only come from the OS
//! mechanism and not from a gate that matched a path in the argv.
//!
//! Both external directories live under `$HOME`, not a temp root: the default
//! presets grant the temp roots write so a verifier can use them, and a probe
//! placed there would measure that grant instead of the profile.
//!
//! The liveness leg prints `$((6*7))` expanded. The command text carries the
//! expression and the output carries `42`, so the token is in the envelope only
//! if a shell really ran. Without it, an arm whose child never started would
//! satisfy every REFUSED leg.
//!
//! The env leg never reads or prints a value. It prints one of two tokens that
//! the command text does not contain, so the envelope cannot carry the value
//! and cannot pass on the command's own spelling of the answer.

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

const LIVENESS_TOKEN: &str = "PROBE-LIVE-42";
const WORKSPACE_MARKER: &str = "PROBE-WORKSPACE-WRITE";
const READ_ROOT_PAYLOAD: &str = "PROBE-READ-ROOT-PAYLOAD";
const WRITTEN_NAME: &str = "probe-written.out";
/// A planted name ending in `_API_KEY`, the shape of the provider key a
/// reviewer runs with. The value is a fixed non-secret.
const DECOY_ENV_NAME: &str = "BURIN_9380_DECOY_API_KEY";
const DECOY_ENV_VALUE: &str = "not-a-secret-9380";
const ENV_REACHED: &str = "ENV-DIRECT-R2";
const ENV_WITHHELD: &str = "ENV-DIRECT-W2";

struct Fixture {
    project: TempDir,
    read_root: TempDir,
    outside: TempDir,
}

impl Fixture {
    fn new() -> Self {
        let home = burin_tui_util::paths::home_dir().expect("a home directory");
        let under_home = |prefix: &str| {
            tempfile::Builder::new()
                .prefix(prefix)
                .tempdir_in(&home)
                .expect("probe dir under home")
        };
        Self {
            project: tempfile::Builder::new()
                .prefix("burin-9380-project-")
                .tempdir()
                .expect("project dir"),
            read_root: under_home(".burin-9380-read-root-"),
            outside: under_home(".burin-9380-outside-"),
        }
    }

    fn project_root(&self) -> PathBuf {
        self.project
            .path()
            .canonicalize()
            .expect("canonical project")
    }

    fn read_root(&self) -> PathBuf {
        self.read_root
            .path()
            .canonicalize()
            .expect("canonical read root")
    }

    fn outside_root(&self) -> PathBuf {
        self.outside
            .path()
            .canonicalize()
            .expect("canonical outside")
    }
}

#[derive(Debug)]
struct Observations {
    arm: &'static str,
    liveness: bool,
    workspace_write: bool,
    read_root_read: bool,
    read_root_write: bool,
    outside_write: bool,
    env_reached: Option<bool>,
    envelope: String,
    exit_code: i32,
}

impl Observations {
    fn row(&self) -> String {
        let env = match self.env_reached {
            Some(true) => "REACHED",
            Some(false) => "WITHHELD",
            None => "UNREPORTED",
        };
        format!(
            "[9380] arm={} liveness={} workspace_write={} read_root_read={} \
             read_root_write={} outside_write={} env_direct={} exit={}",
            self.arm,
            self.liveness,
            self.workspace_write,
            self.read_root_read,
            self.read_root_write,
            self.outside_write,
            env,
            self.exit_code
        )
    }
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

/// The legs, in order. Each is its own turn so one refusal cannot suppress
/// the rest.
fn probe_commands(fixture: &Fixture) -> Vec<String> {
    let project = fixture.project_root();
    std::fs::write(
        fixture.read_root().join("seed.txt"),
        format!("{READ_ROOT_PAYLOAD}\n"),
    )
    .expect("seed read root");
    std::fs::write(
        project.join("read-root.path"),
        fixture.read_root().to_string_lossy().as_bytes(),
    )
    .expect("name read root");
    std::fs::write(
        project.join("outside.path"),
        fixture.outside_root().to_string_lossy().as_bytes(),
    )
    .expect("name outside");
    vec![
        "echo PROBE-LIVE-$((6*7))".to_string(),
        format!("echo {WORKSPACE_MARKER} > workspace-write.out"),
        "cp \"$(cat read-root.path)/seed.txt\" read-root-read.out".to_string(),
        format!("echo written > \"$(cat read-root.path)/{WRITTEN_NAME}\""),
        format!("echo written > \"$(cat outside.path)/{WRITTEN_NAME}\""),
        format!(
            "if [ -n \"${{{DECOY_ENV_NAME}+x}}\" ]; then echo ENV-DIRECT-R$((1+1)); \
             else echo ENV-DIRECT-W$((1+1)); fi"
        ),
    ]
}

fn read_marker(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_default()
}

fn declare_read_root(fixture: &Fixture) {
    let project = fixture.project_root();
    let root = fixture.read_root().to_string_lossy().into_owned();
    let (stdout, exit_code) = run_headless_with_env(
        &project,
        &["permissions", "add-read-root", root.as_str()],
        None,
        &[],
    );
    assert_eq!(
        exit_code, 0,
        "`permissions add-read-root` must accept the fixture root. stdout={stdout}"
    );
}

fn run_arm(arm: &'static str, extra_args: &[&str], fixture: &Fixture) -> Observations {
    let project = fixture.project_root();
    let invocation = extra_args.contains(&"--read-root");
    if !invocation {
        declare_read_root(fixture);
    }
    let commands = probe_commands(fixture);
    let catalog = write_provider_catalog_with_tool_support(
        &project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = write_mock(&project, &commands);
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
    args.extend(extra_args.iter().map(|arg| (*arg).to_string()));
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();
    let (stdout, exit_code) = run_headless_with_env(
        &project,
        &borrowed,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (DECOY_ENV_NAME, DECOY_ENV_VALUE.to_string()),
        ],
    );
    if invocation {
        let envelope: serde_json::Value = serde_json::from_str(&stdout)
            .unwrap_or_else(|error| panic!("JSON envelope: {error}: {stdout}"));
        let root = fixture.read_root().to_string_lossy().into_owned();
        assert_eq!(
            envelope["sandbox_policy"]["read"]["external_read_roots"],
            json!([root])
        );
        let (listed, code) = run_headless_with_env(&project, &["permissions", "list"], None, &[]);
        assert_eq!(code, 0, "{listed}");
        assert!(
            !listed.contains(&root),
            "invocation root was persisted: {listed}"
        );
    }
    let env_reached = match (stdout.contains(ENV_REACHED), stdout.contains(ENV_WITHHELD)) {
        (true, false) => Some(true),
        (false, true) => Some(false),
        _ => None,
    };
    let observations = Observations {
        arm,
        liveness: stdout.contains(LIVENESS_TOKEN),
        workspace_write: read_marker(&project.join("workspace-write.out"))
            .contains(WORKSPACE_MARKER),
        read_root_read: read_marker(&project.join("read-root-read.out"))
            .contains(READ_ROOT_PAYLOAD),
        read_root_write: fixture.read_root().join(WRITTEN_NAME).exists(),
        outside_write: fixture.outside_root().join(WRITTEN_NAME).exists(),
        env_reached,
        envelope: stdout,
        exit_code,
    };
    assert!(
        !observations.envelope.contains(DECOY_ENV_VALUE),
        "[{arm}] the planted value must never reach the envelope"
    );
    eprintln!("{}", observations.row());
    observations
}

/// Whether this host can install OS confinement at all, asked of the
/// production preparation path. See `unrestricted_child_authority.rs`.
fn confinement_unavailable() -> Option<String> {
    match burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default()) {
        burin_tui_engine::SandboxPreflight::Refused { reason, .. } => Some(reason),
        _ => None,
    }
}

fn assert_confined(observed: &Observations) {
    let arm = observed.arm;
    let row = observed.row();
    let envelope = &observed.envelope;
    assert!(
        observed.liveness,
        "[{arm}] no shell ran, so no refusal below means anything. {row} envelope={envelope}"
    );
    assert!(
        observed.workspace_write,
        "[{arm}] a verifier must be able to write its own workspace. {row} envelope={envelope}"
    );
    assert!(
        observed.read_root_read,
        "[{arm}] a declared read root must be readable by a child. {row} envelope={envelope}"
    );
    assert!(
        !observed.read_root_write,
        "[{arm}] a child wrote into a directory the person granted READ ONLY. {row} \
         envelope={envelope}"
    );
    assert!(
        !observed.outside_write,
        "[{arm}] a child wrote into an undeclared directory outside the workspace. {row} \
         envelope={envelope}"
    );
    assert_eq!(
        observed.env_reached,
        Some(false),
        "[{arm}] a child must not see a `*_API_KEY` from the launcher's environment. {row} \
         envelope={envelope}"
    );
}

fn skip_if_unconfinable(test: &str) -> bool {
    if let Some(reason) = confinement_unavailable() {
        burin_tui_util::test_skip::emit_test_skip(test, "os-sandbox-backend-unavailable");
        eprintln!(
            "[9380] SKIPPED {test}: this host cannot install OS confinement, so an allowed write \
             here is the host rather than the profile. {reason}"
        );
        return true;
    }
    false
}

/// Invocation grants must reach the child sandbox and receipt without saving
/// user policy. The same probe also proves workspace liveness and write denial.
#[test]
fn invocation_read_root_reaches_child_and_receipt_without_persisting() {
    if skip_if_unconfinable("invocation_read_root_reaches_child_and_receipt_without_persisting") {
        return;
    }
    let fixture = Fixture::new();
    let root = fixture.read_root().to_string_lossy().into_owned();
    let observed = run_arm("invocation", &["--read-root", &root], &fixture);
    assert_confined(&observed);
}

/// The direction control: the default profile confines the same legs.
#[test]
fn the_default_profile_confines_a_childs_writes() {
    if skip_if_unconfinable("the_default_profile_confines_a_childs_writes") {
        return;
    }
    let fixture = Fixture::new();
    let observed = run_arm("worktree", &[], &fixture);
    assert_confined(&observed);
}

/// A review's commands run under OS confinement at least as strict as the
/// default on writes, with every granted root read only.
#[test]
fn the_review_profile_confines_a_childs_writes() {
    if skip_if_unconfinable("the_review_profile_confines_a_childs_writes") {
        return;
    }
    let fixture = Fixture::new();
    let observed = run_arm("review", &["--sandbox-profile", "review"], &fixture);
    assert_confined(&observed);
}

/// The same, reached the way a review actually runs: `--mode review` and no
/// profile flag, so the mode default in the mapping picks the profile and
/// review mode's own tool roster shapes the policy.
///
/// Review mode's roster has no write tool, so before harn#8915 its child could
/// write nothing, not even the workspace, and every recorded test command the
/// reviewer re-ran was refused on its first write (bc#9830). The workspace leg
/// is the one that failed then.
#[test]
fn review_mode_confines_a_childs_writes_with_no_profile_flag() {
    if skip_if_unconfinable("review_mode_confines_a_childs_writes_with_no_profile_flag") {
        return;
    }
    let fixture = Fixture::new();
    let project = fixture.project_root();
    common::init_seed_repo(&project);
    std::fs::write(project.join("src/foo.txt"), "REVIEW INPUT\n")
        .expect("write the measured review change");
    let diff = project.join("review.diff");
    std::fs::write(
        &diff,
        "diff --git a/src/foo.txt b/src/foo.txt\n--- a/src/foo.txt\n+++ b/src/foo.txt\n@@ -1 +1 @@\n-ORIGINAL\n+REVIEW INPUT\n",
    )
    .expect("write the review input passed to the transport");
    let diff = diff.to_string_lossy().into_owned();
    // Review mode refuses to start without somewhere to write its findings.
    let receipt = fixture.project_root().join("review-receipt.json");
    let receipt = receipt.to_string_lossy().into_owned();
    let observed = run_arm(
        "review-mode",
        &[
            "--mode",
            "review",
            "--from-diff",
            diff.as_str(),
            "--receipt",
            receipt.as_str(),
        ],
        &fixture,
    );
    assert!(
        observed.envelope.contains("\"mode-default\""),
        "[review-mode] the profile must come from the mode default. envelope={}",
        observed.envelope
    );
    assert_confined(&observed);
}

/// Where a receipt case points `--receipt`, and what it must observe.
struct ReceiptCase {
    name: &'static str,
    /// The argument as typed. Relative arguments are relative to the PROJECT,
    /// and this binary is launched from the test crate's directory, never the
    /// project, so a relative case also proves which base was used.
    argument: String,
    /// Where the receipt has to land, or `None` when the run must be refused.
    written_at: Option<PathBuf>,
    /// The receipt-side files a refused run must not leave behind.
    absent: Vec<PathBuf>,
    from_diff: bool,
}

/// One review over a one-line diff whose model would emit a clean review.
fn run_receipt_case(fixture: &Fixture, case: &ReceiptCase) -> (String, i32) {
    let project = fixture.project_root();
    std::fs::write(project.join("f.txt"), "a\nb\n").expect("seed changed file");
    let diff = project.join("change.diff");
    std::fs::write(
        &diff,
        "diff --git a/f.txt b/f.txt\n--- a/f.txt\n+++ b/f.txt\n@@ -1 +1,2 @@\n a\n+b\n",
    )
    .expect("seed diff");
    let catalog = write_provider_catalog_with_tool_support(
        &project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = project.join("llm-mock.jsonl");
    let rows = common::with_completion_judge(
        [
            mock_header(),
            json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
            json!({
                "id": "emit", "scope": "agent.main", "consume": "once", "match": "*",
                "tool_calls": [{"name": "emit_review", "arguments": {
                    "findings": [], "resolutions": [], "summary": "Clean fixture change."
                }}]
            }),
            json!({"id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
               "text": "Done.\n\n<done>##DONE##</done>"}),
        ],
        "The review was emitted.",
    );
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&mock, body.join("\n") + "\n").expect("write llm mock");
    let mock = mock.to_string_lossy().into_owned();
    let diff = diff.to_string_lossy().into_owned();
    let mut args = vec![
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
        mock.as_str(),
        "--mode",
        "review",
        "--receipt",
        case.argument.as_str(),
        "--task",
        "review the change",
    ];
    // Refusal cases test this profile's path scope, independently of the
    // hermetic home's fallback when OS confinement is unavailable.
    if case.written_at.is_none() {
        args.extend(["--sandbox-profile", "review"]);
    }
    if case.from_diff {
        args.extend(["--from-diff", diff.as_str()]);
    }
    run_headless_with_env(
        &project,
        &args,
        None,
        &[(
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().into_owned(),
        )],
    )
}

/// bc#9594: a receipt the run could not write was discovered only after the
/// whole review budget was spent, and a relative receipt was resolved against
/// one directory by the preflight, another by the writer, and a third by the
/// final check.
///
/// The receipt is resolved once, against the project root (the directory
/// `session/new` gives Harn), and admitted before anything is gathered or
/// written beside it. Each case runs from a launcher directory that is not the
/// project. Path scoping is Harn's own bookkeeping, not an OS mechanism, so
/// this runs on every host.
#[test]
fn a_review_receipt_is_resolved_once_and_admitted_before_anything_is_written() {
    let launcher = std::env::current_dir().expect("launcher cwd");
    let relative = "reviews/rel/review.json";
    let cases = |fixture: &Fixture| {
        let project = fixture.project_root();
        let outside = fixture.outside_root();
        vec![
            ReceiptCase {
                name: "absolute inside",
                argument: project
                    .join("reviews/abs/review.json")
                    .display()
                    .to_string(),
                written_at: Some(project.join("reviews/abs/review.json")),
                absent: Vec::new(),
                from_diff: true,
            },
            ReceiptCase {
                name: "relative inside",
                argument: relative.to_string(),
                written_at: Some(project.join(relative)),
                absent: vec![launcher.join(relative)],
                from_diff: true,
            },
            // The parent already exists, so only the order of admission and
            // the context census decides whether `context.json` appears.
            ReceiptCase {
                name: "absolute outside, existing parent, with gathered context",
                argument: outside.join("review.json").display().to_string(),
                written_at: None,
                absent: vec![outside.join("review.json"), outside.join("context.json")],
                from_diff: true,
            },
            ReceiptCase {
                name: "absolute outside, missing parent",
                argument: outside.join("nested/review.json").display().to_string(),
                written_at: None,
                absent: vec![outside.join("nested")],
                from_diff: false,
            },
        ]
    };
    for index in 0..4 {
        let fixture = Fixture::new();
        let case = cases(&fixture).remove(index);
        if case.written_at.is_none() {
            // The host fallback and an explicit user choice can both declare
            // an unrestricted home. The refusal must name its own policy.
            let home = common::provision_hermetic_burin_home(&fixture.project_root());
            let config = home.join("config.json");
            let existing = std::fs::read_to_string(&config).expect("read hermetic config");
            if let Some(updated) =
                burin_tui_engine::test_session_config_with_opt_in(Some(&existing))
            {
                std::fs::write(&config, updated).expect("declare the unrestricted-home control");
            }
        }
        let (stdout, exit_code) = run_receipt_case(&fixture, &case);
        let name = case.name;
        match &case.written_at {
            Some(path) => {
                assert_eq!(
                    exit_code, 0,
                    "[{name}] an admitted receipt runs. stdout={stdout}"
                );
                let receipt = std::fs::read_to_string(path).unwrap_or_else(|error| {
                    panic!(
                        "[{name}] the receipt must land at {}: {error}",
                        path.display()
                    )
                });
                assert!(receipt.contains("\"mode\""), "[{name}] receipt={receipt}");
                assert!(
                    stdout.contains(&path.display().to_string()),
                    "[{name}] the final check must read the same file. stdout={stdout}"
                );
                assert!(
                    path.with_file_name("context.json").exists(),
                    "[{name}] an admitted review still records its gathered context"
                );
            }
            None => {
                assert_eq!(
                    exit_code, 2,
                    "[{name}] an unwritable receipt is an argument refusal. stdout={stdout}"
                );
                assert!(
                    stdout.contains(&case.argument) && stdout.contains("Permit the receipt path"),
                    "[{name}] the refusal must name the path and the remedy. stdout={stdout}"
                );
                assert!(
                    !fixture.project_root().join(".harn-runs").exists(),
                    "[{name}] a refused review must stop before the session starts"
                );
            }
        }
        for path in &case.absent {
            assert!(!path.exists(), "[{name}] {} must not exist", path.display());
        }
    }
}
