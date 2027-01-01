//! Local diff context for headless agent triggers.
//!
//! The sibling of [`crate::github_pr_context`], for the change that has not
//! been pushed yet. That is the ordinary case for a person reviewing their own
//! work: the diff is on disk, there is no pull request, and shelling `gh`
//! would have nothing to fetch.
//!
//! Deliberately a leaf helper, like its sibling. It reads a unified diff,
//! bounds it, renders the same shaped preamble, and leaves model execution,
//! tool policy, and receipts to the existing headless agent path.

use std::path::Path;

use anyhow::{anyhow, Context, Result};
use serde_json::json;

use crate::github_context::truncate_bytes;
use crate::github_pr_context::{GitHubPrContext, DEFAULT_MAX_DIFF_BYTES};
use crate::protected_paths::ProtectedPaths;
use crate::review_diff_projection::project_review_diff;

const SCHEMA: &str = "burin.local_diff_trigger.v1";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalDiffContextOptions {
    /// Path to a unified diff, or `-` to read one from standard input.
    pub source: String,
    pub base_task: Option<String>,
    pub max_diff_bytes: usize,
    pub protected: ProtectedPaths,
}

/// Build the agent task for a local unified diff.
///
/// Returns the same [`GitHubPrContext`] shape its sibling does, so the caller
/// treats a local diff and a fetched pull request identically. The metadata
/// declares a different schema, so a consumer can still tell which one it got
/// and never mistakes a local diff for a reviewed pull request.
pub fn build_agent_task(options: &LocalDiffContextOptions) -> Result<GitHubPrContext> {
    let source = options.source.trim();
    if source.is_empty() {
        return Err(anyhow!(
            "--from-diff requires a path to a unified diff, or - for stdin"
        ));
    }
    let raw = read_source(source)?;
    if raw.trim().is_empty() {
        return Err(anyhow!(
            "--from-diff read an empty diff from {source}. An empty diff is not a clean review; \
             there is nothing to review at all."
        ));
    }
    let max_diff_bytes = if options.max_diff_bytes == 0 {
        DEFAULT_MAX_DIFF_BYTES
    } else {
        options.max_diff_bytes
    };
    let reviewed = project_review_diff(&raw, &options.protected);
    let (diff_text, truncated) = truncate_bytes(&reviewed, max_diff_bytes);
    let stats = DiffStats::of(&raw);
    Ok(GitHubPrContext {
        task: render_task(options, &diff_text, truncated, &stats),
        diff: diff_text.clone(),
        whole_diff: Some(reviewed),
        metadata: json!({
            "schema": SCHEMA,
            "source": source,
            "files_changed": stats.files,
            "lines_added": stats.added,
            "lines_removed": stats.removed,
            "diff_truncated": truncated,
        }),
    })
}

fn read_source(source: &str) -> Result<String> {
    if source == "-" {
        let mut buffer = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut buffer)
            .context("read unified diff from stdin")?;
        return Ok(buffer);
    }
    let path = Path::new(source);
    std::fs::read_to_string(path).with_context(|| format!("read unified diff from {source}"))
}

/// Counts taken from the WHOLE diff, before truncation.
///
/// A reader who is told the change touches three files should be told that
/// even when only part of the diff fitted, so a truncated review cannot
/// silently look like a smaller change than it is.
#[derive(Debug, Default, PartialEq, Eq)]
struct DiffStats {
    files: usize,
    added: usize,
    removed: usize,
}

impl DiffStats {
    fn of(diff: &str) -> Self {
        let mut stats = Self::default();
        for line in diff.lines() {
            if line.starts_with("+++ ") {
                stats.files += 1;
            } else if line.starts_with('+') && !line.starts_with("+++") {
                stats.added += 1;
            } else if line.starts_with('-') && !line.starts_with("---") {
                stats.removed += 1;
            }
        }
        stats
    }
}

fn render_task(
    options: &LocalDiffContextOptions,
    diff: &str,
    truncated: bool,
    stats: &DiffStats,
) -> String {
    let task = options
        .base_task
        .as_deref()
        .map(str::trim)
        .filter(|task| !task.is_empty())
        .unwrap_or("Review this change.");
    let mut out = String::from("Local change under review\n\nPrimary task:\n");
    out.push_str(task);
    out.push_str(&format!(
        "\n\nSource: {}\nFiles changed: {}\nLines added: {}\nLines removed: {}\n",
        options.source, stats.files, stats.added, stats.removed
    ));
    if truncated {
        out.push_str(
            "\nNOTE: the diff below is truncated. The counts above describe the WHOLE change, \
             so treat anything you cannot see as unreviewed rather than unchanged.\n",
        );
    }
    // Rendered, not pasted. Every new-side line carries its absolute line
    // number in the file at the reviewed revision, so the model never has to do
    // the `@@` arithmetic itself. Anchoring still runs against the RAW diff,
    // which travels beside this text in `GitHubPrContext::diff`; the numbers
    // here exist so the model reasons about position correctly, not so it can
    // report one.
    out.push_str(
        "\nDiff. Under each `@@` header, `__new hunk__` lines are prefixed with their line \
         number in the file as it is after the change. The number and the `+`/` ` marker are \
         host annotations; quote the source line as it appears in the file, without those \
         prefixes. `__old hunk__` lines were removed and have no line to comment on.\n\n",
    );
    out.push_str(&crate::review_diff_render::render(diff));
    out.push('\n');
    out
}

#[cfg(test)]
#[path = "local_diff_context_tests.rs"]
mod tests;
