use super::*;
use crate::test_support::SANDBOX_ENV_LOCK;

fn check(id: &str, argv: &[&str], paths: &[&std::path::Path]) -> SandboxProbeCheck {
    SandboxProbeCheck {
        id: id.to_string(),
        argv: argv.iter().map(|arg| arg.to_string()).collect(),
        paths: paths
            .iter()
            .map(|path| path.to_string_lossy().into_owned())
            .collect(),
        env: Default::default(),
        timeout_ms: None,
    }
}

/// A project and a readable fixture outside its grants, under the engine's
/// private build root rather than OS temporary storage, which is writable.
fn project_and_outside_directory() -> (tempfile::TempDir, std::path::PathBuf, tempfile::TempDir) {
    let project_dir = tempfile::tempdir().expect("project");
    let project = project_dir
        .path()
        .canonicalize()
        .expect("canonical project");
    let fixture_root =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("target/sandbox-probe-fixtures");
    std::fs::create_dir_all(&fixture_root).expect("fixture build root");
    let outside = tempfile::tempdir_in(fixture_root).expect("outside directory");
    std::fs::write(outside.path().join("module.py"), "VALUE = 1\n").expect("seed outside file");
    (project_dir, project, outside)
}

/// The claim this module exists for: a directory this machine can read and
/// the agent's sandbox cannot is reported as denied, named in `denied_roots`,
/// and given the one-line remedy. The same call's positive control, a file
/// inside the project, reads, so a denial is not a probe that reads nothing.
#[test]
fn a_directory_outside_every_grant_is_denied_and_named_with_its_remedy() {
    // Other tests point HOME elsewhere and remove it; the probe reads the
    // process environment, so it holds the lock they take.
    let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let (_project_dir, project, outside) = project_and_outside_directory();
    let user_policy = project.join("probe-permission-policy.json");
    let policy_environment =
        burin_tui_util::test_env::EnvGuard::new(&["BURIN_PERMISSION_POLICY_USER_PATH"]);
    policy_environment.set("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);
    std::fs::write(project.join("inside.txt"), "inside\n").expect("seed inside file");
    let outside_path = outside.path().canonicalize().expect("canonical outside");
    let mut request = SandboxProbeRequest {
        checks: vec![check(
            "reads",
            &[],
            &[project.join("inside.txt").as_path(), outside_path.as_path()],
        )],
    };
    // A relative path names a path under the project, where the confined child
    // runs, not under this process's working directory.
    assert!(!std::path::Path::new("inside.txt").exists());
    request.checks[0].paths.push("inside.txt".to_string());
    // A denied file is granted through the directory holding it: a read root
    // is a directory, and `add-read-root` refuses a file.
    let outside_file = outside_path.join("module.py");
    request.checks[0]
        .paths
        .push(outside_file.to_string_lossy().into_owned());
    let report = probe_agent_sandbox(&EngineConfig::default(), &project, &request);

    if report["confinement"]["state"] == "unmeasured" {
        // A host that cannot install the agent's confinement (a Linux runner
        // without Landlock) must say so rather than answer.
        assert_eq!(report["checks"][0]["paths"][1]["sandbox"], "unmeasured");
        assert_eq!(report["denied_roots"], json!([]));
        return;
    }
    let paths = &report["checks"][0]["paths"];
    assert_eq!(
        paths[0]["sandbox"], "readable",
        "positive control: {report:#}"
    );
    assert_eq!(paths[1]["host"], "readable", "{report:#}");
    assert_eq!(paths[1]["sandbox"], "denied", "{report:#}");
    let inside_text = project.join("inside.txt").to_string_lossy().into_owned();
    assert_eq!(paths[2]["path"], json!(inside_text), "{report:#}");
    assert_eq!(paths[2]["host"], "readable", "{report:#}");
    assert_eq!(paths[2]["sandbox"], "readable", "{report:#}");
    assert_eq!(paths[3]["sandbox"], "denied", "{report:#}");
    let outside_text = outside_path.to_string_lossy().into_owned();
    assert_eq!(report["denied_roots"], json!([outside_text]));
    let remedy = add_read_root_command(&outside_text);
    assert!(
        report["summary"]
            .as_array()
            .expect("summary lines")
            .iter()
            .any(|line| line.as_str().is_some_and(|line| line.contains(&remedy))),
        "a person must be told the command that grants the root: {report:#}"
    );

    let apply_remedy = |root: String| {
        burin_tui_permissions::run_permissions_with_evaluator(
            project.to_str().expect("project path"),
            &burin_tui_permissions::ActionArgs::new(Some("add-read-root".into()), vec![root]),
            |_, _| panic!("adding a read root must not evaluate a tool call"),
            Some(burin_tui_permissions::permission_policy::TrustLevel::Trusted),
        )
    };
    let file_error = apply_remedy(outside_file.to_string_lossy().into_owned())
        .expect_err("negative control: the permission command refuses a file");
    assert!(file_error
        .to_string()
        .contains("a read root is a directory"));
    apply_remedy(outside_text).expect("the measured remedy must be accepted by its owner");
    #[cfg(unix)]
    request.checks.push(check(
        "read-root-write-denial",
        &[
            "/bin/sh",
            "-c",
            "printf changed > \"$1\"",
            "probe",
            outside_file.to_str().expect("outside file path"),
        ],
        &[],
    ));
    let granted_engine = EngineConfig::from_process_with_budget_and_sandbox_profile(
        &project,
        crate::BudgetConfig::default(),
        None,
    )
    .expect("load the granted user policy through the headless configuration owner");
    let granted = probe_agent_sandbox(&granted_engine, &project, &request);
    assert_eq!(granted["confinement"]["state"], "installed", "{granted:#}");
    assert_eq!(
        granted["checks"][0]["paths"][3]["sandbox"], "readable",
        "{granted:#}"
    );
    assert_eq!(granted["denied_roots"], json!([]), "{granted:#}");
    #[cfg(unix)]
    assert_eq!(granted["checks"][1]["run"]["success"], false, "{granted:#}");
    assert_eq!(
        std::fs::read_to_string(outside_file).expect("outside file"),
        "VALUE = 1\n"
    );
}

/// The probe child's HOME is the launcher's, read from the process environment
/// when the child is built. Other tests move HOME under `EnvGuard`'s lock, not
/// `SANDBOX_ENV_LOCK`, so a test comparing the child's HOME with its own read
/// holds both and runs against a fixed synthetic HOME.
struct PinnedLauncherHome {
    // Fields drop in order: the lock must go last, after HOME is restored.
    _environment: Option<burin_tui_util::test_env::EnvGuard>,
    _home: tempfile::TempDir,
    _serialized: burin_tui_util::test_env::EnvLock,
}

impl PinnedLauncherHome {
    fn new() -> Self {
        let serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let environment = burin_tui_util::test_env::EnvGuard::new(&["HOME"]);
        let home = tempfile::tempdir().expect("launcher home");
        environment.set("HOME", home.path());
        Self {
            _environment: Some(environment),
            _home: home,
            _serialized: serialized,
        }
    }
}

/// bc#11646. A sibling that moves HOME between the expectation read and the
/// child's spawn made the child report a different HOME than the test read.
/// The sibling runs a fixed script: set HOME, wait for the read, restore.
#[cfg(unix)]
#[test]
fn a_sibling_moving_home_cannot_straddle_the_probe_childs_expectation() {
    use std::sync::mpsc::{channel, RecvTimeoutError};
    use std::time::Duration;

    let launcher = PinnedLauncherHome::new();
    let (moved_tx, moved_rx) = channel();
    let (read_tx, read_rx) = channel::<()>();
    let mut sibling = Some(std::thread::spawn(move || {
        let environment = burin_tui_util::test_env::EnvGuard::new(&["HOME"]);
        environment.set("HOME", "/synthetic/sibling-home");
        moved_tx.send(()).expect("announce the move");
        read_rx.recv().ok();
    }));
    // While the launcher holds HOME the sibling is blocked and never announces.
    let straddled = !matches!(
        moved_rx.recv_timeout(Duration::from_secs(1)),
        Err(RecvTimeoutError::Timeout)
    );
    let expected = std::env::var("HOME").expect("HOME");
    if straddled {
        // An unlocked sibling restores HOME before the child is built.
        read_tx.send(()).expect("release the sibling");
        sibling.take().expect("sibling").join().expect("sibling");
    }
    let project_dir = tempfile::tempdir().expect("project");
    let request = SandboxProbeRequest {
        checks: vec![check("home", &["sh", "-c", "printf %s \"$HOME\""], &[])],
    };
    let report = probe_agent_sandbox(&EngineConfig::default(), project_dir.path(), &request);
    drop(launcher);
    if !straddled {
        read_tx.send(()).expect("release the sibling");
        sibling.take().expect("sibling").join().expect("sibling");
    }
    assert!(
        !straddled,
        "a sibling moved HOME while the launcher held it"
    );
    if report["confinement"]["state"] == "unmeasured" {
        return;
    }
    assert_eq!(report["checks"][0]["run"]["stdout"], expected, "{report:#}");
}

/// A command's own result, not the probe's: a zero exit reads as success and
/// a non-zero exit carries its code, under the agent's confinement. A check's
/// own `env` reaches its command.
#[test]
fn a_command_reports_its_own_exit_under_the_agents_confinement() {
    let _launcher = PinnedLauncherHome::new();
    let project_dir = tempfile::tempdir().expect("project");
    let project = project_dir
        .path()
        .canonicalize()
        .expect("canonical project");
    let policy = run_capability_policy(&EngineConfig::default(), &project.to_string_lossy(), false);
    harn_vm::orchestration::push_execution_policy(policy);
    let projected: std::collections::BTreeMap<_, _> =
        harn_vm::process_sandbox::active_workspace_process_env()
            .into_iter()
            .collect();
    harn_vm::orchestration::pop_execution_policy();
    let expected_home = projected
        .get("HOME")
        .cloned()
        .unwrap_or_else(|| std::env::var("HOME").expect("launcher HOME"));
    let expected_tmp = projected.get("TMPDIR").expect("workspace TMPDIR");
    let expected_target = projected
        .get("CARGO_TARGET_DIR")
        .expect("workspace CARGO_TARGET_DIR");
    let request = SandboxProbeRequest {
        checks: vec![
            check("passes", &["sh", "-c", "echo ok"], &[]),
            check("fails", &["sh", "-c", "exit 3"], &[]),
            SandboxProbeCheck {
                env: [("BURIN_PROBE_OVERLAY".to_string(), "set".to_string())].into(),
                ..check(
                    "overlay",
                    &["sh", "-c", "printf %s \"$BURIN_PROBE_OVERLAY\""],
                    &[],
                )
            },
            check(
                "workspace environment",
                &[
                    "sh",
                    "-c",
                    "printf '%s\\n%s\\n%s\\n' \"$HOME\" \"$TMPDIR\" \"$CARGO_TARGET_DIR\"",
                ],
                &[],
            ),
        ],
    };
    let report = probe_agent_sandbox(&EngineConfig::default(), project_dir.path(), &request);
    if report["confinement"]["state"] == "unmeasured" {
        assert_eq!(report["checks"][0]["run"]["outcome"], "unmeasured");
        return;
    }
    assert_eq!(report["checks"][0]["run"]["success"], true, "{report:#}");
    assert_eq!(report["checks"][0]["run"]["stdout"], "ok\n");
    assert_eq!(report["checks"][1]["run"]["success"], false);
    assert_eq!(report["checks"][1]["run"]["exit_code"], 3);
    assert_eq!(report["checks"][2]["run"]["stdout"], "set", "{report:#}");
    assert_eq!(
        report["checks"][3]["run"]["stdout"],
        format!("{expected_home}\n{expected_tmp}\n{expected_target}\n"),
        "the probe child receives Harn's projected cache and temp environment: {report:#}"
    );
    assert_eq!(report["environment"]["state"], "observed", "{report:#}");
    assert_eq!(report["environment"]["HOME"], expected_home);
    assert_eq!(report["environment"]["TMPDIR"], expected_tmp.as_str());
    assert_eq!(
        report["environment"]["CARGO_TARGET_DIR"],
        expected_target.as_str()
    );
}

/// bc#10392. The probe's child holds the session's restated secret chain, not
/// the launcher's: `burin headless sandbox probe` is how a confined `harn`
/// failure is reproduced, so it must see what a real run's child sees.
#[test]
fn a_probe_child_holds_the_sessions_secret_chain_not_the_launchers() {
    let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let chain = burin_tui_util::test_env::EnvGuard::new(&["HARN_SECRET_PROVIDERS"]);
    chain.set("HARN_SECRET_PROVIDERS", "file");
    let project_dir = tempfile::tempdir().expect("project");
    let request = SandboxProbeRequest {
        checks: vec![check(
            "chain",
            &["sh", "-c", "printf %s \"${HARN_SECRET_PROVIDERS:-unset}\""],
            &[],
        )],
    };
    let report = probe_agent_sandbox(&EngineConfig::default(), project_dir.path(), &request);
    if report["confinement"]["state"] == "unmeasured" {
        assert_eq!(report["checks"][0]["run"]["outcome"], "unmeasured");
        return;
    }
    assert_eq!(report["checks"][0]["run"]["stdout"], "env", "{report:#}");
}

/// The shared launch declaration must admit the product-selected Ruby and
/// Elixir package roots. Losing them made both the actual run and its readiness
/// probe ignore dependencies already provisioned in the workspace.
#[cfg(unix)]
#[test]
fn a_probe_child_uses_the_declared_launcher_toolchain_environment() {
    let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let project_dir = tempfile::tempdir().expect("project");
    let project = project_dir
        .path()
        .canonicalize()
        .expect("canonical project");
    let selected = project.join("selected-cache");
    std::fs::create_dir_all(&selected).expect("selected cache");
    let names = ["GEM_HOME", "MIX_HOME", "HEX_HOME", "PATH", "OPENAI_API_KEY"];
    let environment = burin_tui_util::test_env::EnvGuard::new(&names);
    for name in &names[..3] {
        environment.set(name, &selected);
    }
    let selected_path = format!("{}:/usr/bin:/bin", selected.display());
    environment.set("PATH", &selected_path);
    environment.set(
        "OPENAI_API_KEY",
        "probe-test-credential-must-not-reach-child",
    );
    let request = SandboxProbeRequest {
        checks: vec![check(
            "selected environment",
            &["/bin/sh", "-c", "printf '%s\\n%s\\n%s\\n%s\\n%s\\n' \"$GEM_HOME\" \"$MIX_HOME\" \"$HEX_HOME\" \"$PATH\" \"${OPENAI_API_KEY:+credential-leaked}\""],
            &[],
        )],
    };
    let report = probe_agent_sandbox(&EngineConfig::default(), &project, &request);
    if report["confinement"]["state"] == "unmeasured" {
        assert_eq!(report["checks"][0]["run"]["outcome"], "unmeasured");
        return;
    }
    assert_eq!(report["checks"][0]["run"]["success"], true, "{report:#}");
    let output = report["checks"][0]["run"]["stdout"]
        .as_str()
        .expect("captured output");
    let values: Vec<_> = output.lines().collect();
    assert_eq!(values.len(), 5, "{report:#}");
    assert_eq!(
        values[..3],
        vec![selected.to_str().unwrap(); 3],
        "{report:#}"
    );
    // Harn may prepend its compiler wrapper directory to the configured PATH.
    assert!(values[3].ends_with(&selected_path), "{report:#}");
    assert_eq!(
        values[4], "",
        "provider credentials must not reach the child: {report:#}"
    );
}

#[test]
fn remedy_preserves_a_path_with_spaces_and_an_apostrophe() {
    let path = "/tmp/a user's tools";
    #[cfg(not(windows))]
    assert_eq!(
        add_read_root_command(path),
        "burin headless permissions add-read-root '/tmp/a user'\\''s tools'"
    );
    #[cfg(windows)]
    assert_eq!(
        add_read_root_command(path),
        "burin headless permissions add-read-root \"/tmp/a user's tools\""
    );
}

#[cfg(unix)]
#[test]
fn an_empty_environment_capture_is_not_an_observed_set_of_missing_variables() {
    let missing = parse_observed_environment("");
    assert_eq!(missing["state"], "unmeasured");
    let measured = parse_observed_environment("HOME=/home/example\n__burin_probe_complete__=1\n");
    assert_eq!(measured["state"], "observed");
    assert_eq!(measured["HOME"], "/home/example");
}

/// Absence must not read as an answer. With nothing measured, no path is
/// readable or denied and no root is named.
#[test]
fn an_unmeasured_report_claims_nothing_about_any_path() {
    let request = SandboxProbeRequest {
        checks: vec![check(
            "tool",
            &["tool", "--version"],
            &[std::path::Path::new("/")],
        )],
    };
    let report = unmeasured_report(
        std::path::Path::new("/project"),
        json!({}),
        &request,
        "no mechanism",
    );
    assert_eq!(report["confinement"]["state"], "unmeasured");
    assert_eq!(report["checks"][0]["run"]["outcome"], "unmeasured");
    assert_eq!(report["checks"][0]["paths"][0]["sandbox"], "unmeasured");
    assert_eq!(report["denied_roots"], json!([]));
    assert_eq!(report["environment"], Value::Null);
}
