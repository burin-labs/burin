//! Materialize an issue before model execution, using the shared GitHub transport.

use anyhow::{anyhow, ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::github_context::{run_gh, truncate_bytes};

const BODY_BYTES: usize = 32_000;
const COMMENTS_BYTES: usize = 24_000;
const RECENT_COMMENTS: usize = 20;

#[derive(Debug, PartialEq, Eq)]
struct IssueLocator {
    number: u64,
    repository: Option<String>,
}

#[derive(Deserialize)]
struct Named {
    name: String,
}

#[derive(Deserialize)]
struct Author {
    login: String,
}

#[derive(Deserialize)]
struct Comment {
    author: Option<Author>,
    body: String,
}

#[derive(Deserialize)]
struct Issue {
    number: u64,
    title: String,
    url: String,
    body: String,
    labels: Vec<Named>,
    state: String,
    comments: Vec<Comment>,
}

pub struct GitHubIssueContext {
    pub task: String,
    pub metadata: Value,
}

fn url_locator(reference: &str) -> Option<IssueLocator> {
    let url = url::Url::parse(reference).ok()?;
    if url.scheme() != "https"
        || url.host_str() != Some("github.com")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
    {
        return None;
    }
    let parts: Vec<_> = url.path().trim_end_matches('/').split('/').collect();
    if parts.len() != 5 || parts[3] != "issues" {
        return None;
    }
    let number = parts[4].parse().ok().filter(|number| *number > 0)?;
    let repository = format!("{}/{}", parts[1], parts[2]);
    valid_repository(&repository).then_some(IssueLocator {
        number,
        repository: Some(repository),
    })
}

fn valid_repository(repository: &str) -> bool {
    let parts: Vec<_> = repository.split('/').collect();
    parts.len() == 2
        && parts.iter().all(|part| {
            !part.is_empty()
                && !matches!(*part, "." | "..")
                && part
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
        })
}

fn parse_locator(reference: &str) -> Result<IssueLocator> {
    let reference = reference.trim();
    if let Some(locator) = url_locator(reference) {
        return Ok(locator);
    }
    let (repository, number) = match reference.split_once('#') {
        Some((repository, number)) if valid_repository(repository) => {
            (Some(repository.to_string()), number)
        }
        None => (None, reference),
        _ => return Err(anyhow!("invalid GitHub issue reference {reference:?}")),
    };
    let number = number.parse::<u64>().ok().filter(|number| *number > 0)
        .ok_or_else(|| anyhow!("invalid GitHub issue reference {reference:?}; use an issue URL, owner/repo#number, or number"))?;
    Ok(IssueLocator { number, repository })
}

/// Only a complete URL task is implicit issue input. Prose containing a URL stays prose.
pub fn issue_url_task(task: &str) -> Option<&str> {
    let task = task.trim();
    (!task.chars().any(char::is_whitespace) && url_locator(task).is_some()).then_some(task)
}

pub fn build_agent_task(
    project_root: &str,
    reference: &str,
    base_task: Option<&str>,
) -> Result<GitHubIssueContext> {
    let locator = parse_locator(reference)?;
    let selector = locator.number.to_string();
    let mut args = vec!["issue", "view", selector.as_str()];
    if let Some(repository) = locator.repository.as_deref() {
        args.extend(["--repo", repository]);
    }
    args.extend(["--json", "number,title,url,body,labels,state,comments"]);
    let output = run_gh(project_root, &args)
        .with_context(|| format!("materialize GitHub issue {reference}"))?;
    let issue: Issue = serde_json::from_str(&output)
        .with_context(|| format!("decode GitHub issue {reference}"))?;
    let resolved = url_locator(&issue.url)
        .ok_or_else(|| anyhow!("GitHub returned an invalid issue URL for {reference}"))?;
    ensure!(
        issue.number == locator.number
            && resolved.number == locator.number
            && locator.repository.as_ref().is_none_or(|repo| resolved
                .repository
                .as_ref()
                .is_some_and(|resolved| repo.eq_ignore_ascii_case(resolved))),
        "GitHub returned a different issue for {reference}"
    );
    ensure!(
        matches!(issue.state.as_str(), "OPEN" | "CLOSED"),
        "GitHub returned an unknown issue state for {reference}"
    );
    let (body, body_truncated) = truncate_bytes(&issue.body, BODY_BYTES);
    let selected = &issue.comments[issue.comments.len().saturating_sub(RECENT_COMMENTS)..];
    let mut entries = Vec::new();
    let mut remaining = COMMENTS_BYTES;
    let mut truncated = body_truncated || selected.len() < issue.comments.len();
    for comment in selected.iter().rev() {
        let author = comment
            .author
            .as_ref()
            .map_or("deleted account", |author| author.login.as_str());
        let entry = format!("\n### {author}\n{}\n", comment.body);
        let (entry, cut) = truncate_bytes(&entry, remaining);
        remaining -= entry.len();
        entries.push(entry);
        truncated |= cut;
    }
    entries.reverse();
    let comments = entries.concat();
    let labels = issue
        .labels
        .iter()
        .map(|label| label.name.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    let (labels, labels_cut) = truncate_bytes(&labels, 2_000);
    let (title, title_cut) = truncate_bytes(&issue.title, 1_000);
    truncated |= labels_cut || title_cut;
    let mut task = format!("GitHub issue context\nSource: {}\nState: {}\nTitle: {title}\nLabels: {labels}\n\nIssue body\n{body}\n\nRecent comments\n{comments}", issue.url, issue.state);
    if truncated {
        task.push_str("\n[Issue context truncated]\n");
    }
    if let Some(base) = base_task.filter(|task| !task.trim().is_empty()) {
        task.push_str("\nYour task\n");
        task.push_str(base);
    }
    Ok(GitHubIssueContext {
        task,
        metadata: json!({
            "schema": "burin.github_issue_trigger.v1", "reference": reference,
            "number": issue.number, "repository": resolved.repository, "url": issue.url,
            "state": issue.state, "truncated": truncated,
        }),
    })
}

#[cfg(test)]
mod tests;
