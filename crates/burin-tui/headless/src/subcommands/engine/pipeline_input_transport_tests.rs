//! Exact transport regressions through both production diff builders.

use super::*;
use crate::subcommands::engine::agent_turn_timeouts;
use crate::subcommands::engine::testing::{agent_args, resolved_cheap_primary, EnvGuard};

fn review(context: Option<&GitHubPrContext>) -> Value {
    let mut args = agent_args();
    args.mode = "review".to_string();
    args.receipt = Some("/tmp/review-transport.json".to_string());
    agent_pipeline_input_overlay(
        "/tmp/no-such-project",
        &resolved_cheap_primary(),
        &args,
        agent_turn_timeouts(&args).expect("valid timeout"),
        context,
        None,
        None,
    )["review"]
        .clone()
}

fn patch() -> String {
    format!(
        "diff --git a/source.harn b/source.harn\n--- a/source.harn\n+++ b/source.harn\n@@ -1 +1,22002 @@\n-old\n{}+TAIL_DEFECT\n",
        "+é\n".repeat(22_000),
    )
}

fn local(source: &str, cap: usize) -> GitHubPrContext {
    let root = tempfile::tempdir().expect("tempdir");
    let path = root.path().join("review.diff");
    std::fs::write(&path, source).expect("write diff");
    burin_tui_util::local_diff_context::build_agent_task(
        &burin_tui_util::local_diff_context::LocalDiffContextOptions {
            source: path.display().to_string(),
            base_task: None,
            max_diff_bytes: cap,
            protected: burin_tui_util::protected_paths::ProtectedPaths::default(),
        },
    )
    .expect("local diff context")
}

fn fetched(source: &str, cap: usize) -> GitHubPrContext {
    fetched_result(Some(source), cap)
}

fn fetched_result(source: Option<&str>, cap: usize) -> GitHubPrContext {
    let guard = EnvGuard::new(&["BURIN_GH_BINARY"]);
    let root = tempfile::tempdir().expect("tempdir");
    if let Some(source) = source {
        std::fs::write(root.path().join("patch.diff"), source).expect("write fixture");
    }
    let gh = root.path().join("gh");
    burin_tui_util::test_exec::publish_shell_stub(
        &gh,
        r#"if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  printf '%s\n' '{"number":10240,"title":"transport","url":"https://github.com/example-org/example-repo/pull/10240","headRefName":"lane","baseRefName":"main","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","body":"","author":{"login":"bot"}}'
elif [ "$1" = "pr" ] && [ "$2" = "diff" ]; then
  test -f "$(dirname "$0")/patch.diff" || exit 1
  cat "$(dirname "$0")/patch.diff"
elif [ "$1" = "api" ]; then
  printf '%s\n' 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
else
  exit 1
fi
"#,
    );
    guard.set("BURIN_GH_BINARY", &gh);
    burin_tui_util::github_pr_context::build_agent_task(
        root.path().to_str().expect("utf-8 root"),
        &burin_tui_util::github_pr_context::GitHubPrContextOptions {
            reference: "example-org/example-repo#10240".to_string(),
            base_task: None,
            trigger_comment: None,
            max_diff_bytes: cap,
            protected: burin_tui_util::protected_paths::ProtectedPaths::default(),
        },
    )
    .expect("fetched PR context")
}

#[test]
fn both_canonical_diff_sources_preserve_the_omitted_tail_with_measured_utf8_bytes() {
    let whole = patch();
    assert!(whole.len() > 60_000);
    for source in [local(&whole, 0), fetched(&whole, 0)] {
        assert!(!source.diff.contains("TAIL_DEFECT"));
        assert!(source.task.contains("truncated"));
        // Metadata is not the authority: contradictory prose/flags cannot
        // make the actual served prefix complete.
        let mut source = source;
        source.metadata["diff_truncated"] = json!(false);
        let projected = review(Some(&source));
        assert_eq!(projected["full_diff"], whole);
        assert_eq!(projected["diff"], source.diff);
        assert_eq!(projected["diff_completeness"]["status"], "truncated");
        assert_eq!(projected["diff_completeness"]["whole_bytes"], whole.len());
        assert_eq!(
            projected["diff_completeness"]["served_bytes"],
            source.diff.len()
        );
        assert!(source.diff.len() <= 60_000);
        assert_ne!(whole.len(), whole.chars().count());
    }
}

#[test]
fn complete_inputs_are_measured_on_both_canonical_entrypoints() {
    let whole = patch();
    for source in [local(&whole, whole.len()), fetched(&whole, whole.len())] {
        let projected = review(Some(&source));
        assert_eq!(projected["full_diff"], whole);
        assert_eq!(projected["diff_completeness"]["status"], "complete");
        assert_eq!(projected["diff_completeness"]["whole_bytes"], whole.len());
        assert_eq!(projected["diff_completeness"]["served_bytes"], whole.len());
        assert_eq!(projected["diff_completeness"]["reason"], "");
    }
}

#[test]
fn absence_is_unknown_and_a_supplied_empty_patch_is_a_measured_zero() {
    let absent = review(None);
    assert!(absent["full_diff"].is_null());
    assert_eq!(absent["diff_completeness"]["status"], "unavailable");
    assert!(absent["diff_completeness"]["whole_bytes"].is_null());
    assert!(absent["diff_completeness"]["served_bytes"].is_null());
    let empty = GitHubPrContext {
        task: String::new(),
        metadata: json!({}),
        diff: String::new(),
        whole_diff: Some(String::new()),
    };
    let measured = review(Some(&empty));
    assert_eq!(measured["full_diff"], "");
    assert_eq!(measured["diff_completeness"]["status"], "complete");
    assert_eq!(measured["diff_completeness"]["whole_bytes"], 0);
    assert_eq!(measured["diff_completeness"]["served_bytes"], 0);
}

#[test]
fn failed_fetch_is_unknown_while_a_successful_empty_fetch_measures_zero() {
    let failed = fetched_result(None, 0);
    assert!(failed.whole_diff.is_none());
    let projected = review(Some(&failed));
    assert!(projected["full_diff"].is_null());
    assert_eq!(projected["diff_completeness"]["status"], "unavailable");
    assert!(projected["diff_completeness"]["whole_bytes"].is_null());
    assert!(projected["diff_completeness"]["served_bytes"].is_null());
    let measured = review(Some(&fetched("", 0)));
    assert_eq!(measured["full_diff"], "");
    assert_eq!(measured["diff_completeness"]["status"], "complete");
    assert_eq!(measured["diff_completeness"]["whole_bytes"], 0);
    assert_eq!(measured["diff_completeness"]["served_bytes"], 0);
}

#[test]
fn an_inconsistent_projection_is_unavailable_even_when_byte_counts_match() {
    let source = GitHubPrContext {
        task: String::new(),
        metadata: json!({"diff_truncated": false}),
        whole_diff: Some("+safe\n".to_string()),
        diff: "+evil\n".to_string(),
    };
    let projected = review(Some(&source));
    assert_eq!(projected["full_diff"], "+safe\n");
    assert_eq!(projected["diff_completeness"]["status"], "unavailable");
    assert_eq!(projected["diff_completeness"]["whole_bytes"], 6);
    assert_eq!(projected["diff_completeness"]["served_bytes"], 6);
    assert!(projected["diff_completeness"]["reason"]
        .as_str()
        .expect("reason")
        .contains("not a prefix"));
}
