//! Local triage-feed report renderer.
//!
//! This consumes the same JSON feed shapes the GUI dashboard importer accepts:
//! dashboard feed rows (`events[].envelope`) and raw
//! `harn.triage_event.v1` / `harn.start_my_day.triage_feed.v1` envelopes.

use std::fs;
use std::path::Path;

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use super::selfcontained::usage_err;
use crate::cli::TriageArgs;

const REPORT_SCHEMA: &str = "burin.headless.triage_report.v1";

pub fn run_triage(project_root: &str, args: &TriageArgs) -> Result<Value> {
    if args.action != "report" {
        return Err(usage_err(
            "triage: unsupported action. Usage: triage [report] --feed <json>",
        ));
    }
    let feed = args
        .feed
        .as_deref()
        .ok_or_else(|| usage_err("triage report requires --feed <json>."))?;
    let path = resolve_feed_path(project_root, feed);
    let raw = fs::read_to_string(&path)
        .map_err(|error| anyhow!("could not read triage feed {}: {error}", path.display()))?;
    let value: Value = serde_json::from_str(&raw)
        .map_err(|error| anyhow!("could not parse triage feed {}: {error}", path.display()))?;
    triage_report(&value)
}

fn resolve_feed_path(project_root: &str, feed: &str) -> std::path::PathBuf {
    let path = Path::new(feed);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    }
}

fn triage_report(feed: &Value) -> Result<Value> {
    let events = event_values(feed);
    if events.is_empty() {
        return Err(usage_err("triage feed contains no events."));
    }
    let items: Vec<Value> = events
        .iter()
        .enumerate()
        .map(|(idx, event)| item_report(event, idx))
        .collect();
    let item_count = items.len();
    let evidence_ref_count = items
        .iter()
        .map(|item| item["evidence_refs"].as_array().map_or(0, Vec::len))
        .sum::<usize>();
    let needs_review_count = items
        .iter()
        .filter(|item| item["needs_review"].as_bool().unwrap_or(false))
        .count();
    let drift_proposal_count = items
        .iter()
        .filter(|item| !item["drift_proposal"].is_null())
        .count();
    let escalated_count = items
        .iter()
        .filter(|item| {
            item["metrics"]["escalated"].as_bool().unwrap_or(false)
                || item["metrics"]["escalation_reason"].as_str().is_some()
        })
        .count();
    let costs: Vec<f64> = items
        .iter()
        .filter_map(|item| item["metrics"]["cost_per_item_usd"].as_f64())
        .collect();
    Ok(json!({
        "schema": REPORT_SCHEMA,
        "action": "triage",
        "item_count": item_count,
        "evidence_ref_count": evidence_ref_count,
        "needs_review_count": needs_review_count,
        "drift_proposal_count": drift_proposal_count,
        "escalated_count": escalated_count,
        "escalation_rate": rate(escalated_count, item_count),
        "cost_per_item_usd": mean(&costs),
        "items": items,
    }))
}

fn event_values(feed: &Value) -> Vec<&Value> {
    if let Some(items) = feed.as_array() {
        return items.iter().collect();
    }
    if let Some(items) = feed.get("events").and_then(Value::as_array) {
        return items.iter().collect();
    }
    if let Some(items) = feed
        .get("data")
        .and_then(|data| data.get("events"))
        .and_then(Value::as_array)
    {
        return items.iter().collect();
    }
    if feed.get("envelope").is_some()
        || text(feed, &["schema"]).is_some_and(|schema| schema.contains("triage"))
        || feed.get("provider").is_some()
        || feed.get("source_provider").is_some()
    {
        return vec![feed];
    }
    Vec::new()
}

fn item_report(event: &Value, idx: usize) -> Value {
    let envelope = event.get("envelope").unwrap_or(event);
    let triage = envelope
        .get("triage")
        .or_else(|| envelope.get("triage_metadata"))
        .unwrap_or(envelope);
    let source_url = first_text(&[
        text(event, &["source_url"]),
        text(envelope, &["source_url"]),
    ]);
    let explicit_evidence_refs = explicit_evidence_refs(event, envelope, triage);
    let evidence_refs = evidence_refs(explicit_evidence_refs.clone(), event, envelope, source_url);
    let verifier_needs_review = first_text(&[
        text(triage, &["verifier_status"]),
        text(envelope, &["verifier_status"]),
    ])
    .is_some_and(|status| status == "needs_review" || status == "missing_evidence");
    let needs_review = explicit_evidence_refs.is_empty()
        || bool_value(triage, &["needs_review"]).unwrap_or(false)
        || verifier_needs_review;
    json!({
        "id": first_text(&[
            text(envelope, &["dedupe_key"]),
            text(event, &["dedupe_key"]),
            text(envelope, &["id"]),
            text(event, &["id"]),
        ])
        .map_or_else(|| format!("triage-{idx}"), ToString::to_string),
        "kind": item_kind(event, envelope, triage, source_url),
        "summary": text(envelope, &["summary"]).unwrap_or("Triage item needs review."),
        "source_provider": first_text(&[
            text(event, &["source_provider"]),
            text(envelope, &["provider"]),
        ]).unwrap_or("unknown"),
        "source_url": source_url,
        "evidence_refs": evidence_refs,
        "needs_review": needs_review,
        "suggested_reviewers": strings_first(&[triage, envelope, event], &[
            "reviewer_suggestions",
            "suggested_reviewers",
            "reviewers",
        ]),
        "suggested_labels": strings_first(
            &[triage, envelope, event],
            &["label_suggestions", "suggested_labels"],
        ),
        "drift_proposal": drift_proposal(triage),
        "metrics": metrics(event, envelope, triage),
    })
}

fn item_kind(
    event: &Value,
    envelope: &Value,
    triage: &Value,
    source_url: Option<&str>,
) -> &'static str {
    let raw = first_text(&[
        text(triage, &["item_kind"]),
        text(triage, &["triage_item_kind"]),
        text(envelope, &["source_kind"]),
        text(event, &["source_kind"]),
    ])
    .unwrap_or_default()
    .to_ascii_lowercase();
    if raw.contains("pull_request")
        || raw == "pr"
        || source_url.is_some_and(|url| url.contains("/pull/"))
    {
        "pull_request"
    } else if raw.contains("issue")
        || raw.contains("ticket")
        || source_url.is_some_and(|url| url.contains("/issues/"))
    {
        "issue"
    } else {
        "generic"
    }
}

fn explicit_evidence_refs(event: &Value, envelope: &Value, triage: &Value) -> Vec<Value> {
    let mut refs = Vec::new();
    for source in [
        triage.get("evidence_refs"),
        envelope.get("evidence_refs"),
        event.get("evidence_refs"),
    ]
    .into_iter()
    .flatten()
    {
        if let Some(items) = source.as_array() {
            refs.extend(items.iter().filter_map(evidence_ref));
        }
    }
    refs
}

fn evidence_refs(
    mut refs: Vec<Value>,
    event: &Value,
    envelope: &Value,
    source_url: Option<&str>,
) -> Value {
    if let Some(url) = source_url {
        refs.push(json!({
            "id": url,
            "kind": evidence_kind(None, Some(url)),
            "label": source_label(url),
            "url": url,
        }));
    }
    for source in [
        envelope.get("related_refs"),
        event.get("related_refs"),
        event.get("receipt_refs"),
    ]
    .into_iter()
    .flatten()
    {
        if let Some(items) = source.as_array() {
            refs.extend(items.iter().filter_map(related_evidence_ref));
        }
    }
    dedupe_json_refs(refs)
}

fn evidence_ref(value: &Value) -> Option<Value> {
    let id = first_text(&[
        text(value, &["id"]),
        text(value, &["external_id"]),
        text(value, &["ref"]),
        text(value, &["url"]),
        text(value, &["label"]),
    ])?;
    let url = text(value, &["url"]);
    Some(json!({
        "id": id,
        "kind": evidence_kind(text(value, &["kind"]), url),
        "label": text(value, &["label"]),
        "url": url,
        "external_id": first_text(&[text(value, &["external_id"]), text(value, &["ref"])]),
        "excerpt": text(value, &["excerpt"]),
    }))
}

fn related_evidence_ref(value: &Value) -> Option<Value> {
    let id = first_text(&[
        text(value, &["id"]),
        text(value, &["url"]),
        text(value, &["label"]),
    ])?;
    let url = text(value, &["url"]);
    Some(json!({
        "id": id,
        "kind": evidence_kind(text(value, &["kind"]), url),
        "label": text(value, &["label"]),
        "url": url,
        "external_id": text(value, &["external_id"]),
    }))
}

fn evidence_kind(raw: Option<&str>, url: Option<&str>) -> &'static str {
    match raw.unwrap_or_default() {
        "pr" | "pull_request" | "pull-request" => "pull_request",
        "issue" | "ticket" => "issue",
        "comment" => "comment",
        "commit" => "commit",
        "check_run" | "check-run" => "check_run",
        "workflow_run" | "workflow-run" => "workflow_run",
        "receipt" => "receipt",
        "source" => "source",
        _ if url.is_some_and(|u| u.contains("/pull/")) => "pull_request",
        _ if url.is_some_and(|u| u.contains("/issues/")) => "issue",
        _ => "other",
    }
}

fn source_label(url: &str) -> &'static str {
    if url.contains("/pull/") {
        "Pull request"
    } else if url.contains("/issues/") {
        "GitHub issue"
    } else {
        "Source"
    }
}

fn dedupe_json_refs(refs: Vec<Value>) -> Value {
    let mut seen = std::collections::BTreeSet::new();
    Value::Array(
        refs.into_iter()
            .filter(|value| {
                let keys: std::collections::BTreeSet<String> = ["id", "url"]
                    .iter()
                    .filter_map(|key| value.get(*key).and_then(Value::as_str))
                    .map(|raw| raw.to_string())
                    .collect();
                !keys.is_empty()
                    && !keys.iter().any(|key| seen.contains(key))
                    && keys.into_iter().all(|key| seen.insert(key))
            })
            .collect(),
    )
}

fn drift_proposal(triage: &Value) -> Value {
    let Some(drift) = triage.get("drift_proposal").or_else(|| triage.get("drift")) else {
        return Value::Null;
    };
    json!({
        "kind": first_text(&[text(drift, &["kind"]), text(drift, &["type"])]).unwrap_or("other"),
        "title": first_text(&[text(drift, &["title"]), text(drift, &["summary"])]).unwrap_or("Review tracker drift"),
        "proposed_action": first_text(&[
            text(drift, &["proposed_action"]),
            text(drift, &["action"]),
            text(drift, &["suggested_action"]),
        ]).unwrap_or("Review tracker drift"),
        "rationale": first_text(&[text(drift, &["rationale"]), text(drift, &["reason"])]),
        "evidence_ref_ids": strings_first(&[drift], &["evidence_ref_ids", "evidence_refs"]),
        "requires_approval": true,
    })
}

fn metrics(event: &Value, envelope: &Value, triage: &Value) -> Value {
    let metrics = triage
        .get("metrics")
        .or_else(|| triage.get("value_metrics"))
        .or_else(|| triage.get("model_metrics"))
        .or_else(|| envelope.get("metrics"))
        .or_else(|| event.get("metrics"))
        .unwrap_or(&Value::Null);
    let escalation_reason = first_text(&[
        text(metrics, &["escalation_reason"]),
        text(triage, &["escalation_reason"]),
        text(envelope, &["escalation_reason"]),
    ]);
    json!({
        "model_tier": first_text(&[
            text(metrics, &["model_tier"]),
            text(metrics, &["tier"]),
            text(triage, &["model_tier"]),
        ]),
        "model": first_text(&[text(metrics, &["model"]), text(metrics, &["model_id"])]),
        "cost_per_item_usd": first_number(&[
            number(metrics, &["cost_per_item_usd"]),
            number(metrics, &["cost_usd"]),
            number(triage, &["cost_per_item_usd"]),
        ]),
        "escalation_rate": first_number(&[
            number(metrics, &["escalation_rate"]),
            number(triage, &["escalation_rate"]),
        ]),
        "escalated": bool_value(metrics, &["escalated"])
            .or_else(|| bool_value(triage, &["escalated"]))
            .unwrap_or(escalation_reason.is_some()),
        "escalation_reason": escalation_reason,
        "acceptance_rate": first_number(&[
            number(metrics, &["acceptance_rate"]),
            number(metrics, &["accept_rate"]),
            number(triage, &["acceptance_rate"]),
        ]),
        "override_rate": first_number(&[
            number(metrics, &["override_rate"]),
            number(triage, &["override_rate"]),
        ]),
    })
}

fn text<'a>(value: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut current = value;
    for segment in path {
        current = current.get(*segment)?;
    }
    current.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn number(value: &Value, path: &[&str]) -> Option<f64> {
    let mut current = value;
    for segment in path {
        current = current.get(*segment)?;
    }
    current.as_f64()
}

fn bool_value(value: &Value, path: &[&str]) -> Option<bool> {
    let mut current = value;
    for segment in path {
        current = current.get(*segment)?;
    }
    current.as_bool()
}

fn first_text<'a>(values: &[Option<&'a str>]) -> Option<&'a str> {
    values.iter().copied().flatten().next()
}

fn first_number(values: &[Option<f64>]) -> Option<f64> {
    values.iter().copied().flatten().next()
}

fn strings_first(values: &[&Value], keys: &[&str]) -> Vec<String> {
    for value in values {
        for key in keys {
            if let Some(items) = value.get(*key).and_then(Value::as_array) {
                let strings: Vec<String> = items
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .collect();
                if !strings.is_empty() {
                    return strings;
                }
            }
        }
    }
    Vec::new()
}

fn rate(numerator: usize, denominator: usize) -> Option<f64> {
    if denominator == 0 {
        None
    } else {
        Some(numerator as f64 / denominator as f64)
    }
}

fn mean(values: &[f64]) -> Option<f64> {
    if values.is_empty() {
        None
    } else {
        Some(values.iter().sum::<f64>() / values.len() as f64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn report_preserves_evidence_drift_and_value_metrics() {
        let feed = json!({
            "events": [{
                "source_provider": "github",
                "source_url": "https://github.com/example-org/example-repo/pull/42",
                "envelope": {
                    "schema": "harn.triage_event.v1",
                    "provider": "github",
                    "source_kind": "pull_request",
                    "source_url": "https://github.com/example-org/example-repo/pull/42",
                    "dedupe_key": "triage:github:pr42",
                    "summary": "PR #42 touches model routing",
                    "suggested_reviewers": ["routing-owner"],
                    "triage": {
                        "item_kind": "pull_request",
                        "suggested_labels": ["area:ai-llm"],
                        "evidence_refs": [{
                            "id": "pr-42",
                            "kind": "pull_request",
                            "label": "PR #42",
                            "url": "https://github.com/example-org/example-repo/pull/42"
                        }],
                        "drift_proposal": {
                            "kind": "update_labels",
                            "proposed_action": "Add area:ai-llm"
                        },
                        "metrics": {
                            "model_tier": "value",
                            "cost_per_item_usd": 0.002,
                            "escalation_rate": 0.25,
                            "acceptance_rate": 0.75,
                            "override_rate": 0.1
                        }
                    }
                }
            }]
        });

        let report = triage_report(&feed).expect("report");
        assert_eq!(report["schema"], REPORT_SCHEMA);
        assert_eq!(report["item_count"], 1);
        assert_eq!(report["evidence_ref_count"], 1);
        assert_eq!(report["needs_review_count"], 0);
        assert_eq!(report["drift_proposal_count"], 1);
        assert_eq!(report["items"][0]["kind"], "pull_request");
        assert_eq!(
            report["items"][0]["suggested_reviewers"][0],
            "routing-owner"
        );
        assert_eq!(
            report["items"][0]["drift_proposal"]["requires_approval"],
            true
        );
        assert_eq!(report["cost_per_item_usd"], 0.002);
    }

    #[test]
    fn missing_evidence_requires_review() {
        let feed = json!({
            "schema": "harn.triage_event.v1",
            "provider": "github",
            "source_kind": "issue",
            "source_url": "https://github.com/example-org/example-repo/issues/1516",
            "summary": "Issue needs grooming",
            "triage": {
                "item_kind": "issue",
                "verifier_status": "missing_evidence"
            }
        });

        let report = triage_report(&feed).expect("report");
        assert_eq!(report["item_count"], 1);
        assert_eq!(report["needs_review_count"], 1);
        assert_eq!(report["evidence_ref_count"], 1);
        assert_eq!(report["items"][0]["needs_review"], true);
    }

    #[test]
    fn report_covers_value_model_triage_acceptance_fixture() {
        let feed: Value = serde_json::from_str(include_str!(
            "../../../../../Tests/BurinCoreTests/Fixtures/DashboardTriage/value-model-feed.json"
        ))
        .expect("fixture json");

        let report = triage_report(&feed).expect("report");

        assert_eq!(report["schema"], REPORT_SCHEMA);
        assert_eq!(report["item_count"], 3);
        assert_eq!(report["evidence_ref_count"], 7);
        assert_eq!(report["needs_review_count"], 1);
        assert_eq!(report["drift_proposal_count"], 3);
        assert_eq!(report["escalated_count"], 1);
        assert_eq!(report["escalation_rate"], 1.0 / 3.0);
        let mean_cost = report["cost_per_item_usd"].as_f64().expect("mean cost");
        assert!((mean_cost - 0.008666666666666666).abs() < f64::EPSILON);

        assert_eq!(report["items"][0]["kind"], "pull_request");
        assert_eq!(report["items"][0]["metrics"]["model_tier"], "value");
        assert_eq!(report["items"][0]["needs_review"], false);

        assert_eq!(report["items"][1]["source_provider"], "linear");
        assert_eq!(report["items"][1]["kind"], "issue");
        assert_eq!(report["items"][1]["drift_proposal"]["kind"], "close_stale");
        assert_eq!(
            report["items"][1]["drift_proposal"]["evidence_ref_ids"],
            json!(["linear-bur-1516", "pr-1910"])
        );

        assert_eq!(report["items"][2]["kind"], "issue");
        assert_eq!(report["items"][2]["needs_review"], true);
        assert_eq!(report["items"][2]["metrics"]["escalated"], true);
        assert_eq!(
            report["items"][2]["metrics"]["escalation_reason"],
            "conflicting issue acceptance and linked PR state"
        );
    }
}
