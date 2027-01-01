//! Adapter from review CLI/trigger inputs to the repository-context gatherer.

use burin_tui_util::{
    github_pr_context::GitHubPrContext, protected_paths::ProtectedPaths, review_repo_context,
};
use serde_json::Value;

use crate::cli::AgentArgs;

use super::REVIEW_MODE;

/// A JSON file holding the gathered review context to use instead of gathering it.
pub(super) const REVIEW_CONTEXT_FIXTURE_ENV: &str = "BURIN_REVIEW_CONTEXT_FIXTURE";

/// Gather the repository facts this review can be shown.
///
/// Pull-request triggers bind revision-backed facts to their advertised exact
/// head. Local diffs retain the facts available from the checkout even when no
/// GitHub repository identity exists. Runs with neither input stay silent.
pub(super) fn gather_for(
    args: &AgentArgs,
    pr_context: Option<&GitHubPrContext>,
    project_root: &str,
    protected: &ProtectedPaths,
) -> Option<Value> {
    if args.mode.trim() != REVIEW_MODE {
        return None;
    }
    // The calibration replay supplies the gathered context a historical review
    // saw (its pull-request body), so a replay does not depend on reaching
    // GitHub. An unreadable fixture is ignored rather than half-applied.
    if let Some(fixture) = std::env::var_os(REVIEW_CONTEXT_FIXTURE_ENV) {
        if let Some(context) = std::fs::read_to_string(&fixture)
            .ok()
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        {
            return Some(context);
        }
    }
    let from_flag = args
        .review_pr
        .as_deref()
        .and_then(review_repo_context::parse_review_pr);
    let from_metadata = pr_context.and_then(|context| {
        let repository = context.metadata.get("repository")?.as_str()?.to_string();
        let number = context.metadata.get("number")?.as_i64()?;
        Some((repository, number))
    });
    let identity = from_flag.or(from_metadata);
    if identity.is_none() && args.from_diff.is_none() {
        return None;
    }
    let (repository, pr_number) = identity.unwrap_or_default();
    let author = pr_context
        .and_then(|context| context.metadata.get("author"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .filter(|author| !author.is_empty())
        .unwrap_or_else(|| {
            review_repo_context::resolve_author(&repository, pr_number, project_root)
        });
    // The whole change for counting and naming files, the truncated text for
    // quoting and locating them. Passing one where the other belongs is the
    // defect this pair exists to prevent.
    let whole_diff = pr_context
        .and_then(|context| context.whole_diff.as_deref())
        .unwrap_or("");
    let prompt_diff = pr_context
        .map(|context| context.diff.as_str())
        .unwrap_or("");
    let head_rev = pr_context
        .and_then(|context| context.metadata.get("head_sha"))
        .and_then(Value::as_str)
        .filter(|_| args.from_pr.is_some())
        .map(str::to_string)
        .unwrap_or_else(|| {
            if args.from_diff.is_some() {
                "HEAD".to_string()
            } else {
                String::new()
            }
        });
    let base_rev = pr_context
        .and_then(|context| context.metadata.get("base_sha"))
        .and_then(Value::as_str)
        .filter(|_| args.from_pr.is_some())
        .map(str::to_string)
        .or_else(|| {
            args.review_base_rev
                .as_deref()
                .map(str::trim)
                .filter(|rev| !rev.is_empty())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "HEAD^".to_string());
    Some(review_repo_context::gather(
        &review_repo_context::ReviewRepoContextOptions {
            repository,
            pr_number,
            author,
            base_rev,
            head_rev,
            changed_files_from_worktree: args.from_diff.is_some(),
            project_root: project_root.to_string(),
            protected: protected.clone(),
        },
        whole_diff,
        prompt_diff,
    ))
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::subcommands::engine::testing::agent_args;

    #[test]
    fn local_review_gathers_repository_context_without_github_identity() {
        let project = tempfile::tempdir().expect("project");
        std::fs::write(
            project.path().join("changed.rs"),
            "pub fn changed_body() {}\n",
        )
        .expect("changed file");
        let args = AgentArgs {
            mode: REVIEW_MODE.to_string(),
            from_diff: Some("change.diff".to_string()),
            ..agent_args()
        };
        let trigger = GitHubPrContext {
            task: "review".to_string(),
            metadata: json!({"schema": "burin.local_diff_trigger.v1"}),
            diff: "diff --git a/changed.rs b/changed.rs\n--- a/changed.rs\n+++ b/changed.rs\n"
                .to_string(),
            whole_diff: Some(
                "diff --git a/changed.rs b/changed.rs\n--- a/changed.rs\n+++ b/changed.rs\n"
                    .to_string(),
            ),
        };

        let context = gather_for(
            &args,
            Some(&trigger),
            project.path().to_str().expect("project path"),
            &ProtectedPaths::default(),
        )
        .expect("local context");

        assert!(
            context.get("schema").is_none(),
            "the version has one owner, the pipeline"
        );
        assert_eq!(
            context["changed_file_contents"]["entries"][0]["content"],
            json!("pub fn changed_body() {}\n")
        );
        assert_eq!(context["author_trajectory"]["available"], json!(false));
        assert_eq!(context["sibling_pull_requests"]["available"], json!(false));
    }
}
