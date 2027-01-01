//! Tests for [`super`], the local-diff trigger context.

use super::*;

// A real unified diff, spelled with `concat!` rather than line continuations.
// A `\`-continued literal eats the leading whitespace of the next line, which
// silently stripped the space off the context line and made this fixture a
// diff git would never emit.
const DIFF: &str = concat!(
    "--- a/src/lib.rs\n",
    "+++ b/src/lib.rs\n",
    "@@ -1,3 +1,3 @@\n",
    " fn keep() {}\n",
    "-fn old() {}\n",
    "+fn new() {}\n",
);

fn options(source: &str) -> LocalDiffContextOptions {
    LocalDiffContextOptions {
        source: source.to_string(),
        base_task: None,
        max_diff_bytes: DEFAULT_MAX_DIFF_BYTES,
        protected: crate::protected_paths::ProtectedPaths::default(),
    }
}

fn write_diff(name: &str, body: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join("burin-local-diff-tests");
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join(name);
    std::fs::write(&path, body).expect("write diff");
    path
}

#[test]
fn a_unified_diff_becomes_a_task_carrying_the_change() {
    let path = write_diff("basic.diff", DIFF);
    let context =
        build_agent_task(&options(path.to_str().expect("utf8"))).expect("diff builds a task");
    // The task carries the change as numbered hunks, so the model never does
    // the `@@` arithmetic itself.
    assert!(context.task.contains("2 +fn new() {}"), "{}", context.task);
    assert!(context.task.contains("__old hunk__"), "{}", context.task);
    // The RAW bytes travel separately, because that is what a finding's line is
    // resolved against. Rendering the prompt must never move the anchor.
    assert!(context.diff.contains("+fn new() {}"));
    assert!(!context.diff.contains("__new hunk__"));
    assert_eq!(
        context.metadata["schema"],
        json!("burin.local_diff_trigger.v1")
    );
    assert_eq!(context.metadata["lines_added"], json!(1));
    assert_eq!(context.metadata["lines_removed"], json!(1));
    assert_eq!(context.metadata["files_changed"], json!(1));
    assert_eq!(context.metadata["diff_truncated"], json!(false));
}

#[test]
fn an_empty_diff_is_refused_rather_than_reviewed() {
    // The load-bearing negative. An empty diff reviewed successfully would
    // report no findings, which reads exactly like a clean change — the
    // confusion review mode exists to prevent.
    let path = write_diff("empty.diff", "   \n\n");
    let error = build_agent_task(&options(path.to_str().expect("utf8")))
        .expect_err("an empty diff must be refused");
    assert!(error.to_string().contains("not a clean review"));
}

#[test]
fn a_missing_diff_names_the_path_it_could_not_read() {
    let error = build_agent_task(&options("/tmp/burin-no-such-diff-file.diff"))
        .expect_err("a missing diff must fail");
    assert!(error.to_string().contains("burin-no-such-diff-file.diff"));
}

#[test]
fn an_empty_source_is_refused_before_any_read() {
    let error = build_agent_task(&options("   ")).expect_err("an empty source must fail");
    assert!(error.to_string().contains("--from-diff requires"));
}

#[test]
fn truncation_still_reports_the_whole_changes_counts() {
    // Counts come from the whole diff, so a truncated review cannot look like
    // a smaller change than it is.
    let big = format!("--- a/x\n+++ b/x\n{}", "+line\n".repeat(400));
    let path = write_diff("big.diff", &big);
    let mut opts = options(path.to_str().expect("utf8"));
    opts.max_diff_bytes = 200;
    let context = build_agent_task(&opts).expect("large diff builds a task");
    assert_eq!(context.metadata["diff_truncated"], json!(true));
    assert_eq!(context.metadata["lines_added"], json!(400));
    assert!(context
        .task
        .contains("treat anything you cannot see as unreviewed"));
}

#[test]
fn an_explicit_task_supersedes_the_default() {
    let path = write_diff("task.diff", DIFF);
    let mut opts = options(path.to_str().expect("utf8"));
    opts.base_task = Some("Check the error paths only.".to_string());
    let context = build_agent_task(&opts).expect("diff builds a task");
    assert!(context.task.contains("Check the error paths only."));
}
