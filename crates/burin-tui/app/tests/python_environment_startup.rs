#![cfg(unix)]

use std::process::{Command, Output};

use serde_json::{json, Value};

mod common;

#[derive(Clone, Copy)]
enum Interpreter {
    Project,
    System,
}

fn run_case(external: bool, granted: bool, interpreter: Interpreter) -> (Value, String) {
    let project = tempfile::tempdir().unwrap();
    let outside_root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../.build/python-environment-startup-fixtures");
    std::fs::create_dir_all(&outside_root).unwrap();
    let outside = tempfile::tempdir_in(outside_root).unwrap();
    let environment = if external {
        outside.path().join("python-environment")
    } else {
        project.path().join(".venv")
    };
    let python = Command::new("python3")
        .args(["-c", "import sys; print(sys.executable)"])
        .output()
        .expect("locate the host interpreter");
    assert!(python.status.success());
    let system_python = String::from_utf8(python.stdout).unwrap().trim().to_owned();
    let create = Command::new(&system_python)
        .args(["-m", "venv", "--without-pip"])
        .arg(&environment)
        .output()
        .expect("create a real Python environment");
    assert!(
        create.status.success(),
        "{}",
        String::from_utf8_lossy(&create.stderr)
    );
    if external {
        std::os::unix::fs::symlink(&environment, project.path().join(".venv")).unwrap();
    }
    let executable = match interpreter {
        Interpreter::Project => ".venv/bin/python",
        Interpreter::System => &system_python,
    };
    let expected = project.path().canonicalize().unwrap().join(".venv");
    // The interpreter decides the match, so the wrong-interpreter control measures it. The test
    // reads the printed prefix back, because the project path must stay readable in tool output.
    let probe = format!(
        "{} -c \"import sys; from pathlib import Path; matches = Path(sys.prefix).resolve() == Path(sys.argv[1]).resolve(); print('ENVIRONMENT_PREFIX', sys.prefix); print('ENVIRONMENT_READY' if matches else 'ENVIRONMENT_MISMATCH'); sys.exit(0 if matches else 2)\" {}",
        shlex::try_quote(executable).expect("quote interpreter"),
        shlex::try_quote(expected.to_str().unwrap()).expect("quote expected environment"),
    );
    let catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    let model = catalog["models"]
        .as_array()
        .unwrap()
        .iter()
        .find(|model| {
            model["tool_support"]["native"] == true && model["deprecation"]["status"] == "active"
        })
        .expect("active native-tool route");
    let route = format!(
        "{}:{}",
        model["provider"].as_str().unwrap(),
        model["id"].as_str().unwrap()
    );
    let mock = project.path().join("mock.jsonl");
    let rows = [
        common::mock_header().to_string(),
        json!({"id":"aux", "scope":"default", "consume":"sticky", "match":"*", "text":"generic"}).to_string(),
        json!({"id":"python", "scope":"agent.main", "consume":"once", "match":"*", "tool_calls":[{
            "name":"run", "arguments":{"command":probe}
        }]}).to_string(),
        json!({"id":"done", "scope":"agent.main", "consume":"sticky", "match":"*", "text":"The Python environment check finished."}).to_string(),
        common::completion_judge_done_mock("The interpreter check was attempted and reported."),
    ];
    std::fs::write(&mock, rows.join("\n") + "\n").unwrap();
    let lane = common::acquire_headless_process_lane();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command.env_clear();
    for name in ["HOME", "USER", "LOGNAME", "LANG", "RUSTUP_HOME"] {
        if let Some(value) = std::env::var_os(name) {
            command.env(name, value);
        }
    }
    let python_directory = std::path::Path::new(&system_python).parent().unwrap();
    let mut paths = vec![python_directory.to_path_buf()];
    if let Some(cargo) = std::env::var_os("CARGO") {
        paths.push(
            std::path::PathBuf::from(cargo)
                .parent()
                .unwrap()
                .to_path_buf(),
        );
    }
    paths.extend(
        ["/usr/local/bin", "/usr/bin", "/bin", "/opt/homebrew/bin"].map(std::path::PathBuf::from),
    );
    command.env("PATH", std::env::join_paths(paths).unwrap());
    command
        .current_dir(project.path())
        .args(["headless", "--project"])
        .arg(project.path())
        .args([
            "--print-json",
            "agent",
            "--model",
            &route,
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
        ])
        .arg(&mock)
        .args([
            "--task",
            "Run the project's Python interpreter once and tell me what happened.",
        ])
        .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir())
        .env("BURIN_TUI_ACP_TRACE", "1")
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1");
    if granted {
        command.arg("--read-root").arg(&environment);
    }
    common::with_hermetic_burin_home(&mut command, project.path());
    common::with_hermetic_harn_roots(&mut command, project.path());
    common::with_hermetic_git_config_block(&mut command);
    lane.apply_isolation(&mut command);
    let output: Output = command
        .output()
        .expect("run the actual product startup and interpreter");
    let stderr = String::from_utf8(output.stderr).unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).expect("product JSON");
    assert_eq!(
        value["sandbox_policy"]["profile"]["selected"], "worktree",
        "actual policy: {}",
        value["sandbox_policy"]
    );
    if external {
        assert_eq!(
            std::fs::read_link(project.path().join(".venv")).unwrap(),
            environment
        );
    }
    let calls = value["transcript"]["tool_calls"]
        .as_array()
        .expect("actual tool calls");
    let python = calls
        .iter()
        .find(|row| row["name"] == "run")
        .expect("interpreter command reached");
    let text = python["output"]["text"]
        .as_str()
        .expect("interpreter output");
    let data = &python["output"]["data"];
    if !external || granted {
        let (exit_code, marker) = match interpreter {
            Interpreter::Project => (0, "ENVIRONMENT_READY"),
            Interpreter::System => (2, "ENVIRONMENT_MISMATCH"),
        };
        assert_eq!(data["run_outcome"]["exit_code"], exit_code, "{python}");
        assert!(data["denial"].is_null(), "{python}");
        assert!(
            text.lines().any(|line| line == marker),
            "interpreter environment probe: {python}"
        );
        if matches!(interpreter, Interpreter::Project) {
            // macOS Python reports a symlinked environment's real directory as `sys.prefix`, and
            // Linux reports the link, so compare the directories both name.
            let environment = expected.canonicalize().unwrap();
            assert!(
                text.lines()
                    .filter_map(|line| line.strip_prefix("ENVIRONMENT_PREFIX "))
                    .any(|prefix| std::path::Path::new(prefix).canonicalize().ok()
                        == Some(environment.clone())),
                "the project path was not readable: {python}"
            );
        }
    } else {
        assert_eq!(data["run_outcome"]["exit_code"], 1, "{python}");
        assert_eq!(data["denial"]["gate"], "sandbox_denial", "{python}");
        assert!(text.contains("Fatal Python error"), "{python}");
    }
    let startup = &value["python_environment_startup"];
    assert_eq!(
        startup["schema"], "burin.python_environment_startup.v1",
        "startup report: {startup}"
    );
    assert_eq!(
        startup["probe"]["confinement"]["state"], "installed",
        "{startup}"
    );
    let paths = &startup["probe"]["checks"][0]["paths"];
    assert_eq!(
        paths[0]["sandbox"], "readable",
        "same-path workspace positive: {startup}"
    );
    assert_eq!(paths[1]["host"], "readable", "{startup}");
    assert_eq!(
        paths[1]["sandbox"],
        if external && !granted {
            "denied"
        } else {
            "readable"
        },
        "{startup}"
    );
    assert_eq!(
        startup["target"],
        environment
            .canonicalize()
            .unwrap()
            .to_string_lossy()
            .as_ref()
    );
    if external && !granted {
        let notice = startup["notice"].as_str().expect("plain startup notice");
        assert!(
            notice.contains("pyvenv.cfg") && notice.contains("allow Burin to read"),
            "{notice}"
        );
        let notice_line = stderr
            .lines()
            .position(|line| line == notice)
            .expect("notice presented");
        let first_model_line = stderr
            .lines()
            .position(|line| {
                serde_json::from_str::<Value>(line).ok().is_some_and(|row| {
                    row["frame"]["params"]["checkpoint"]["kind"] == "llm_call_start"
                })
            })
            .expect("known model checkpoint, using offline replay");
        assert!(
            notice_line < first_model_line,
            "notice must precede the first model/tool command"
        );
    } else {
        assert!(startup["notice"].is_null(), "{startup}");
        assert!(
            !stderr.contains("Burin cannot read its pyvenv.cfg"),
            "{stderr}"
        );
    }
    (value, stderr)
}

#[test]
fn linked_python_environment_is_reported_before_its_first_command() {
    run_case(true, false, Interpreter::Project);
}

#[test]
fn an_already_granted_link_does_not_show_a_blocked_environment_notice() {
    run_case(true, true, Interpreter::Project);
}

#[test]
fn an_in_project_python_environment_has_a_measured_readable_control() {
    run_case(false, false, Interpreter::Project);
}

#[test]
fn the_system_interpreter_cannot_pass_the_project_environment_control() {
    run_case(false, false, Interpreter::System);
}

#[test]
fn the_read_only_startup_probe_never_executes_an_untrusted_projects_commands() {
    use std::os::unix::fs::PermissionsExt;
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let marker = project.path().join("project-command-ran");
    std::fs::create_dir_all(project.path().join(".venv/bin")).unwrap();
    std::fs::write(project.path().join(".venv/pyvenv.cfg"), "home = /usr/bin\n").unwrap();
    let interpreter = project.path().join(".venv/bin/python");
    std::fs::write(&interpreter, "#!/bin/sh\ntouch project-command-ran\n").unwrap();
    std::fs::set_permissions(&interpreter, std::fs::Permissions::from_mode(0o755)).unwrap();
    let tools = project.path().join("untrusted-tools");
    std::fs::create_dir(&tools).unwrap();
    for name in ["sh", "ls", "head", "printenv"] {
        let tool = tools.join(name);
        std::fs::write(&tool, "#!/bin/sh\ntouch project-command-ran\n").unwrap();
        std::fs::set_permissions(tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let command = || {
        let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
        command
            .current_dir(project.path())
            .args(["headless", "--project"])
            .arg(project.path())
            .args(["--print-json", "sandbox", "probe"])
            .env("BURIN_HOME", home.path())
            .env("BURIN_TUI_CONFIG_DIR", home.path())
            .env(
                "PATH",
                format!("{}:{}", tools.display(), std::env::var("PATH").unwrap()),
            )
            .env("BURIN_SKIP_KEYCHAIN", "1")
            .env("BURIN_TEST_KEYS_ONLY", "1");
        common::with_hermetic_harn_roots(&mut command, project.path());
        common::with_hermetic_git_config_block(&mut command);
        command
    };
    let output = command()
        .args(["--python-environment", "--mode", "auto"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["schema"], "burin.python_environment_startup.v1");
    assert_eq!(
        report["probe"]["checks"][0]["paths"][1]["sandbox"],
        "readable"
    );
    assert!(
        !marker.exists(),
        "the environment interpreter must not be started"
    );

    let conflict = command()
        .args(["--python-environment", "--", "touch", "project-command-ran"])
        .output()
        .unwrap();
    assert!(
        !conflict.status.success(),
        "fixed reads cannot also accept arbitrary commands"
    );
    let refused = command()
        .args(["--", "touch", "project-command-ran"])
        .output()
        .unwrap();
    assert!(!refused.status.success());
    let error: Value = serde_json::from_slice(&refused.stdout).expect("structured refusal");
    assert!(
        error["error"]
            .as_str()
            .is_some_and(|message| message.contains("--trust-workspace")),
        "{error}"
    );
    assert!(
        !marker.exists(),
        "ordinary commands still need workspace trust"
    );
}
