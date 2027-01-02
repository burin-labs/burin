//! A selected project must govern startup even when the shell starts at home.
//! Linux cannot subtract credential reads from a writable home-directory
//! grant, so probing the launch directory instead refuses a valid project.

#![cfg(target_os = "linux")]

use std::path::Path;
use std::process::Output;

mod common;

fn turn(project: &Path, home: &Path, fixture: &Path) -> Output {
    let lane = common::acquire_headless_process_lane();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .current_dir(home)
        .args(["headless", "--project"])
        .arg(project)
        .args([
            "--trust-workspace",
            "agent",
            "--sandbox-profile",
            "worktree",
            "--model",
            "gpt-6-luna",
            "--llm-mock",
        ])
        .arg(fixture)
        .args([
            "--print-json",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "Reply with the smoke marker and stop.",
        ])
        .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir())
        .env("BURIN_TUI_ACP_TRACE", "1")
        .env("BURIN_SKIP_KEYCHAIN", "1");
    common::with_hermetic_burin_home(&mut command, project);
    common::with_hermetic_harn_roots(&mut command, project);
    common::with_hermetic_git_config_block(&mut command);
    lane.apply_isolation(&mut command);
    // The fake home is only this child's HOME and cwd, never the test runner's.
    command.env("HOME", home);
    command.output().expect("run the built headless product")
}

fn model_attempts(output: &Output) -> usize {
    String::from_utf8_lossy(&output.stderr)
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter(|event| event["frame"]["params"]["checkpoint"]["kind"] == "llm_call_start")
        .count()
}

#[test]
fn a_home_directory_launch_checks_the_selected_project_without_widening_home() {
    if let burin_tui_engine::SandboxPreflight::Refused { reason, .. } =
        burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default())
    {
        burin_tui_util::test_skip::emit_test_skip(
            "a_home_directory_launch_checks_the_selected_project_without_widening_home",
            &reason,
        );
        return;
    }
    let fixture = tempfile::tempdir().unwrap();
    let project = fixture.path().join("project");
    let home = fixture.path().join("home");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(home.join(".ssh")).unwrap();
    std::fs::write(home.join(".ssh/fixture"), "private fixture").unwrap();
    let mock = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../scripts/fixtures/ui-smoke-prompt-reply.jsonl");
    assert!(mock.is_file(), "the scoped mock fixture must exist");

    let output = turn(&project, &home, &mock);
    let envelope = common::headless_turn_envelope(&output, "launch from home with --project");
    assert!(output.status.success(), "{envelope:#}");
    assert_eq!(envelope["assistant_text"], "UI_SMOKE_FIXTURE_OWNED_REPLY");
    assert_eq!(envelope["completed"], true);
    assert_eq!(envelope["usage"]["llm_call_attempts"], 1);
    assert_eq!(
        model_attempts(&output),
        1,
        "the trace counter must observe a known attempt"
    );
    assert_eq!(
        envelope["sandbox_policy"]["profile"]["selected"],
        "worktree"
    );
    let network = &envelope["sandbox_policy"]["network"];
    assert_eq!(network["child_proxy_requested"], true);
    assert_eq!(network["posture"], "proxy-allowlist");
    assert!(network["child_network_allow"]
        .as_array()
        .expect("the requested hosts")
        .iter()
        .any(|host| host == "registry.npmjs.org:443"));

    // The same constructor must still refuse an actual writable HOME grant.
    // Making startup unconditional would satisfy the positive arm alone.
    let output = turn(&home, &home, &mock);
    let envelope = common::headless_turn_envelope(&output, "home is the selected project");
    assert!(!output.status.success(), "{envelope:#}");
    assert_eq!(envelope["terminal_class"], "tool_policy_rejected");
    assert_eq!(envelope["completed"], false);
    assert!(
        envelope.get("usage").is_none(),
        "the selected project was refused before a turn existed"
    );
    assert_eq!(model_attempts(&output), 0);
    assert_eq!(
        std::fs::read_to_string(home.join(".ssh/fixture")).unwrap(),
        "private fixture"
    );
}
