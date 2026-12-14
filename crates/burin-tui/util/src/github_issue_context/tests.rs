use super::*;

#[test]
fn issue_references_and_whole_url_tasks_have_one_identity() {
    for reference in [
        "https://github.com/example-org/example-repo/issues/9453",
        "example-org/example-repo#9453",
    ] {
        assert_eq!(
            parse_locator(reference).unwrap(),
            IssueLocator {
                number: 9453,
                repository: Some("example-org/example-repo".into())
            }
        );
    }
    assert_eq!(
        parse_locator("9453").unwrap(),
        IssueLocator {
            number: 9453,
            repository: None
        }
    );
    let url = "https://github.com/example-org/example-repo/issues/9453";
    assert_eq!(issue_url_task(url), Some(url));
    for task in [
        format!("Fix {url}"),
        format!("{url} please"),
        url.replace("github.com", "github.com.evil"),
        url.replace("issues", "pull"),
    ] {
        assert!(issue_url_task(&task).is_none(), "{task}");
    }
    for reference in [
        "0",
        "-1",
        "owner/repo#0",
        "not-an-issue",
        "https://evil.example/github.com/a/b/issues/1",
    ] {
        assert!(parse_locator(reference).is_err(), "{reference}");
    }
}

#[cfg(unix)]
#[test]
fn gh_issue_context_is_bounded_and_a_failed_read_is_an_error() {
    use crate::github_context::GH_BINARY_ENV;
    let guard = crate::test_env::EnvGuard::new(&[GH_BINARY_ENV]);
    let dir = tempfile::tempdir().unwrap();
    let gh = dir.path().join("gh");
    let issue = json!({
        "number":9453,"title":"Read the issue","url":"https://github.com/example-org/example-repo/issues/9453",
        "state":"OPEN","labels":[{"name":"launch"}],"body":"é".repeat(BODY_BYTES),
        "comments":(0..22).map(|number| json!({"author":{"login":"octo"},"body":format!("comment-{number}: {}", "x".repeat(2_000))})).collect::<Vec<_>>()
    });
    // The existing publisher avoids executing a file while it is being replaced.
    crate::test_exec::publish_shell_stub(&gh, &format!("cat <<'ISSUE'\n{issue}\nISSUE\n"));
    guard.set(GH_BINARY_ENV, &gh);
    for reference in [
        "9453",
        "example-org/example-repo#9453",
        "EXAMPLE-ORG/Example-Repo#9453",
        "https://github.com/example-org/example-repo/issues/9453",
        "https://github.com/Example-Org/EXAMPLE-REPO/issues/9453",
    ] {
        let context = build_agent_task(
            dir.path().to_str().unwrap(),
            reference,
            Some("Fix this defect"),
        )
        .unwrap();
        assert!(context.task.contains("Read the issue"));
        assert!(
            context.task.contains("comment-21:"),
            "most recent comment must survive truncation"
        );
        assert!(!context.task.contains("comment-0:"));
        assert!(context.task.ends_with("Your task\nFix this defect"));
        assert!(context.task.len() < BODY_BYTES + COMMENTS_BYTES + 4_000);
        assert_eq!(context.metadata["schema"], "burin.github_issue_trigger.v1");
        assert_eq!(context.metadata["repository"], "example-org/example-repo");
        assert_eq!(context.metadata["truncated"], true);
    }
    crate::test_exec::publish_shell_stub(&gh, "echo 'not authenticated' >&2\nexit 42\n");
    let error = build_agent_task(dir.path().to_str().unwrap(), "9453", None)
        .err()
        .expect("failed gh must refuse");
    let message = format!("{error:#}");
    assert!(
        message.contains("9453") && message.contains("not authenticated"),
        "{message}"
    );
}
