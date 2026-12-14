//! Exercise issue materialization through the actual headless command.

#[cfg(unix)]
mod common;

#[cfg(unix)]
#[test]
fn issue_url_task_dry_run_materializes_context_and_refuses_failed_reads() {
    use common::{run_headless_with_env, write_provider_catalog_with_tool_support};
    use serde_json::{json, Value};

    let project = tempfile::tempdir().unwrap();
    let catalog = write_provider_catalog_with_tool_support(
        project.path(),
        "catalog.json",
        true,
        false,
        "native",
    );
    let gh = project.path().join("gh");
    let issue = json!({
        "number":9453,"title":"Materialized issue title","url":"https://github.com/example-org/example-repo/issues/9453",
        "state":"OPEN","labels":[{"name":"launch"}],"body":"Materialized issue body",
        "comments":[{"author":{"login":"octo"},"body":"Materialized recent comment"}]
    });
    burin_tui_util::test_exec::publish_shell_stub(&gh, &format!("cat <<'ISSUE'\n{issue}\nISSUE\n"));
    let env = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().into_owned(),
        ),
        ("BURIN_GH_BINARY", gh.to_string_lossy().into_owned()),
    ];
    let url = "https://github.com/example-org/example-repo/issues/9453";
    let (stdout, code) = run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--dry-run",
            "--model",
            "fixture-fast",
            "--no-web",
            "--task",
            url,
        ],
        None,
        &env,
    );
    assert_eq!(code, 0, "{stdout}");
    let value: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(
        value["github_trigger"]["schema"],
        "burin.github_issue_trigger.v1"
    );
    assert_eq!(value["github_trigger"]["number"], 9453);
    assert_eq!(value["github_trigger"]["truncated"], false);
    let preview = value.to_string();
    for expected in [
        "Materialized issue title",
        "Materialized issue body",
        "Materialized recent comment",
    ] {
        assert!(
            preview.contains(expected),
            "dry-run must show {expected}: {value}"
        );
    }
    burin_tui_util::test_exec::publish_shell_stub(&gh, "echo 'issue access denied' >&2\nexit 42\n");
    let (stdout, code) = run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--from-issue",
            "9453",
            "--task",
            "Fix it",
            "--model",
            "nonexistent-model-must-not-be-resolved",
        ],
        None,
        &env,
    );
    assert_ne!(code, 0, "{stdout}");
    let value: Value = serde_json::from_str(&stdout).unwrap();
    let error = value["error"].as_str().unwrap();
    assert!(
        error.contains("9453") && error.contains("issue access denied"),
        "{error}"
    );
    assert!(
        !error.contains("nonexistent-model"),
        "GitHub refusal must precede model resolution: {error}"
    );
}
