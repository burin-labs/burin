//! Native acquisition of the review's issue contracts. GitHub interprets
//! references; Harn alone budgets the acquired bodies for the model.
use super::{available, run, text, unavailable, ReviewContextSection, ReviewRepoContextOptions};
use super::{GH_BINARY_ENV, MAX_INTENT_ISSUES};
use regex::Regex;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::sync::LazyLock;

// Match GitHub's rendered identity, not the author's Markdown reference syntax.
// PR links, external links and code-block text do not carry this issue URL.
static ISSUE_ANCHOR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"<a\b[^>]*\bdata-url="([^"]+)"[^>]*>"#).expect("fixed GitHub issue-anchor pattern")
});
static ISSUE_URL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/issues/([0-9]+)$"#)
        .expect("fixed GitHub issue-identity pattern")
});

#[derive(Debug, Clone, PartialEq, Eq)]
struct IssueReference {
    url: String,
    repository: String,
    number: i64,
}

fn issue_identity(url: &str) -> Option<IssueReference> {
    let capture = ISSUE_URL.captures(url)?;
    let number = capture[3].parse::<i64>().ok()?;
    (number > 0).then(|| IssueReference {
        url: url.to_owned(),
        repository: format!("{}/{}", &capture[1], &capture[2]),
        number,
    })
}

fn references(pull: &Value) -> Vec<IssueReference> {
    let mut seen = BTreeSet::new();
    ISSUE_ANCHOR
        .captures_iter(&text(pull, "bodyHTML"))
        .filter_map(|capture| {
            let reference = issue_identity(&capture[1])?;
            seen.insert(reference.url.clone()).then_some(reference)
        })
        .collect()
}

pub(super) fn gather(options: &ReviewRepoContextOptions) -> ReviewContextSection {
    if options.repository.is_empty() || options.pr_number <= 0 {
        return unavailable("no pull request was named for this run");
    }
    let Some((owner, name)) = options.repository.split_once('/') else {
        return unavailable("the repository is not an owner/name pair");
    };
    let query = "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){number title body bodyHTML url closingIssuesReferences(first:100){totalCount nodes{number title body url}}}}}";
    let query_arg = format!("query={query}");
    let owner_arg = format!("owner={owner}");
    let name_arg = format!("name={name}");
    let number_arg = format!("number={}", options.pr_number);
    let args = [
        "api",
        "graphql",
        "-f",
        &query_arg,
        "-f",
        &owner_arg,
        "-f",
        &name_arg,
        "-F",
        &number_arg,
    ];
    let raw = match run(GH_BINARY_ENV, "gh", &args, &options.project_root) {
        Ok(raw) => raw,
        Err(reason) => return unavailable(reason),
    };
    let Some(mut entries) = entries(&raw) else {
        return unavailable("the pull request query returned output this run could not parse");
    };
    // The pure projection names every reference. Only missing bodies within
    // the acquisition ceiling need another native read.
    for entry in entries.iter_mut().skip(1).take(MAX_INTENT_ISSUES) {
        if entry["available"] == true {
            continue;
        }
        let repository = text(entry, "repository");
        let number = entry["number"].as_i64().unwrap_or_default();
        if repository.is_empty() || number <= 0 {
            continue;
        }
        let endpoint = format!("repos/{repository}/issues/{number}");
        match run(
            GH_BINARY_ENV,
            "gh",
            &["api", &endpoint],
            &options.project_root,
        ) {
            Ok(raw) => match serde_json::from_str::<Value>(&raw) {
                Ok(issue)
                    if issue["number"].as_i64() == Some(number)
                        && issue["pull_request"].is_null()
                        && issue["body"].is_string() =>
                {
                    *entry = body_entry("issue", &issue, &text(entry, "url"));
                }
                _ => {
                    entry["reason"] = json!(
                        "the issue read returned no readable issue body; read its URL directly"
                    )
                }
            },
            Err(reason) => entry["reason"] = json!(format!("issue body unavailable: {reason}")),
        }
    }
    available(entries)
}

/// Public pure projection used by the native acquisition path and its tests.
/// Issue identities are deduplicated by canonical URL, never by number alone.
pub fn entries(raw: &str) -> Option<Vec<Value>> {
    let parsed: Value = serde_json::from_str(raw).ok()?;
    let pull = parsed.get("data")?.get("repository")?.get("pullRequest")?;
    if !pull.is_object() {
        return None;
    }
    let mut first = body_entry("pull_request", pull, &text(pull, "url"));
    first["reference_scan_available"] = json!(pull["bodyHTML"].is_string());
    let mut out = vec![first];
    let mut seen = BTreeSet::new();
    let closed = pull["closingIssuesReferences"]["nodes"].as_array();
    if let Some(issues) = closed {
        for issue in issues {
            let url = text(issue, "url");
            if !url.is_empty() && !seen.insert(url.clone()) {
                continue;
            }
            let mut entry = body_entry("issue", issue, &url);
            if out.len() > MAX_INTENT_ISSUES {
                entry["body"] = json!("");
                entry["available"] = json!(false);
                entry["reason"] =
                    json!("issue body omitted by acquisition budget; read its URL directly");
            }
            out.push(entry);
        }
    }
    for reference in references(pull) {
        if !seen.insert(reference.url.clone()) {
            continue;
        }
        out.push(json!({
            "kind": "issue", "number": reference.number, "url": reference.url,
            "repository": reference.repository, "title": "", "body": "",
            "available": false,
            "reason": if out.len() > MAX_INTENT_ISSUES {
                "issue body omitted by acquisition budget; read its URL directly"
            } else {
                "referenced issue body has not been acquired; read its URL directly"
            },
        }));
    }
    let returned = closed.map_or(0, Vec::len);
    let total = pull["closingIssuesReferences"]["totalCount"]
        .as_u64()
        .unwrap_or(returned as u64);
    if total > returned as u64 {
        out.push(json!({"kind": "issue", "available": false,
            "reason": format!("{} additional closing issue references were not returned; read the pull request directly", total - returned as u64),
            "url": text(pull, "url")}));
    }
    Some(out)
}

fn body_entry(kind: &str, row: &Value, url: &str) -> Value {
    let mut entry = json!({
        "kind": kind, "number": row["number"], "title": text(row, "title"),
        "body": without_comments(&text(row, "body")), "url": url,
        "available": row["body"].is_string(),
        "body_complete": row["body"].is_string(),
        "reason": if row["body"].is_string() { "" } else { "body unavailable; read its URL directly" },
    });
    if let Some(identity) =
        issue_identity(url).filter(|identity| row["number"].as_i64() == Some(identity.number))
    {
        entry["repository"] = json!(identity.repository);
    }
    entry
}

fn without_comments(body: &str) -> String {
    let mut kept = String::new();
    let mut rest = body;
    while let Some(start) = rest.find("<!--") {
        kept.push_str(&rest[..start]);
        match rest[start..].find("-->") {
            Some(end) => rest = &rest[start + end + 3..],
            None => {
                rest = "";
                break;
            }
        }
    }
    kept.push_str(rest);
    kept.trim().to_string()
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn gather_reads_partial_issue_contract_and_preserves_failed_reads() {
        let env = EnvGuard::new(&[GH_BINARY_ENV]);
        let dir = tempfile::tempdir().expect("fixture");
        let query = json!({"data": {"repository": {"pullRequest": {
            "number": 10217, "title": "Partial work", "body": "Refs #10206 items: 1, 2",
            "bodyHTML": "<a data-url=\"https://github.com/example-org/example-repo/issues/10206\">#10206</a>",
            "closingIssuesReferences": {"nodes": [], "totalCount": 0}
        }}}});
        let issue = json!({"number": 10206, "title": "Portable artifacts",
            "body": format!("{}\nNo public product is needed.", "x".repeat(2084))});
        std::fs::write(dir.path().join("issue.json"), issue.to_string()).expect("issue");
        let script = dir.path().join("gh");
        std::fs::write(
            &script,
            concat!(
                "#!/bin/sh\n",
                "printf '%s\\n' \"$2\" >> \"${0%/*}/calls\"\n",
                "case \"$2\" in\n",
                "graphql) cat \"${0%/*}/query.json\";;\n",
                "repos/example-org/example-repo/issues/10206)\n",
                "  if test -f \"${0%/*}/failure\"; then exit 1; fi\n",
                "  cat \"${0%/*}/issue.json\";;\n",
                "*) exit 2;;\n",
                "esac\n",
            ),
        )
        .expect("script");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).expect("mode");
        env.set(GH_BINARY_ENV, &script);
        let options = ReviewRepoContextOptions {
            repository: "example-org/example-repo".into(),
            pr_number: 10217,
            project_root: dir.path().to_string_lossy().into_owned(),
            ..ReviewRepoContextOptions::default()
        };
        let mut closing = query.clone();
        closing["data"]["repository"]["pullRequest"]["bodyHTML"] = json!("");
        closing["data"]["repository"]["pullRequest"]["closingIssuesReferences"] = json!({
            "totalCount": 1,
            "nodes": [{"number": 10206, "title": "Portable artifacts", "body": null,
                "url": "https://github.com/example-org/example-repo/issues/10206"}]
        });
        for query in [query, closing] {
            std::fs::write(dir.path().join("query.json"), query.to_string()).expect("query");
            std::fs::write(dir.path().join("calls"), "").expect("reset calls");
            if dir.path().join("failure").exists() {
                std::fs::remove_file(dir.path().join("failure")).expect("reset failed read");
            }
            let section = gather(&options);
            assert!(section.available);
            assert_eq!(section.entries.len(), 2);
            assert_eq!(section.entries[1]["available"], true);
            assert!(section.entries[1]["body"]
                .as_str()
                .unwrap()
                .contains("No public product is needed."));
            assert_eq!(
                std::fs::read_to_string(dir.path().join("calls")).unwrap(),
                "graphql\nrepos/example-org/example-repo/issues/10206\n"
            );

            std::fs::write(dir.path().join("failure"), "fail").expect("negative control");
            let section = gather(&options);
            assert_eq!(section.entries[1]["available"], false);
            assert!(section.entries[1]["reason"]
                .as_str()
                .unwrap()
                .contains("unavailable"));
            assert_eq!(
                section.entries[1]["url"],
                "https://github.com/example-org/example-repo/issues/10206"
            );
        }
    }
}
