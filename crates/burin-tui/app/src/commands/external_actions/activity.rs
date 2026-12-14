use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use burin_tui_external_actions::{ActivityEntry, Ledger, LedgerView, SpendSummary};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

const DEFAULT_ACTIVITY_LIMIT: usize = 20;
const DEFAULT_SPEND_DAYS: i64 = 30;

pub(super) fn run(root: &Path, command: &str, args: &[String]) -> Result<String, String> {
    let ledger = Ledger::open(root.join("external-actions.sqlite"))?;
    match command {
        "/activity" => Ok(render_activity(&ledger.list(parse_limit(args)?)?)),
        "/spend" => {
            let days = parse_days(args)?;
            let since_ms = now_ms()?.saturating_sub(days.saturating_mul(86_400_000));
            Ok(render_spend(&ledger.spend_summary(since_ms)?, days))
        }
        _ => Err(burin_tui_util::localized_format!(
            "Unknown external-action history command: {command}",
            command = command
        )),
    }
}

fn parse_limit(args: &[String]) -> Result<usize, String> {
    match args {
        [] => Ok(DEFAULT_ACTIVITY_LIMIT),
        [value] => value
            .parse::<usize>()
            .ok()
            .filter(|limit| (1..=200).contains(limit))
            .ok_or_else(|| {
                burin_tui_util::localization::translate("Usage: /activity [1-200]").to_string()
            }),
        _ => Err(burin_tui_util::localization::translate("Usage: /activity [1-200]").to_string()),
    }
}

fn parse_days(args: &[String]) -> Result<i64, String> {
    match args {
        [] => Ok(DEFAULT_SPEND_DAYS),
        [value] => value
            .parse::<i64>()
            .ok()
            .filter(|days| (1..=3650).contains(days))
            .ok_or_else(|| {
                burin_tui_util::localization::translate("Usage: /spend [days]").to_string()
            }),
        _ => Err(burin_tui_util::localization::translate("Usage: /spend [days]").to_string()),
    }
}

fn now_ms() -> Result<i64, String> {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| error.to_string())?
        .as_millis();
    i64::try_from(millis).map_err(|_| {
        burin_tui_util::localization::translate("System time is outside the supported range.")
            .to_string()
    })
}

fn render_activity(value: &LedgerView) -> String {
    if value.entries.is_empty() {
        return burin_tui_util::localization::translate("No governed activity recorded yet.")
            .to_string();
    }
    let mut lines =
        vec![burin_tui_util::localization::translate("Recent governed activity:").to_string()];
    for entry in &value.entries {
        match entry {
            ActivityEntry::ExternalAction(entry) => {
                let money = entry
                    .external_spend
                    .as_ref()
                    .map_or_else(String::new, |money| {
                        format!(
                            ", {} {} {}",
                            amount_state_label(entry.status.as_str()),
                            safety::format_minor(money.amount_minor),
                            money.currency
                        )
                    });
                lines.push(format!(
                    "- [{}] {}{money}, {}",
                    entry.environment.as_str(),
                    entry.status.as_str(),
                    entry.summary
                ));
                lines.push(burin_tui_util::localized_format!(
                    "  When: {}",
                    format_activity_time(i128::from(entry.updated_at_ms))
                ));
                if !entry.policy_evaluations.is_empty() {
                    lines.push(burin_tui_util::localized_format!(
                        "  Policy: {}",
                        entry
                            .policy_evaluations
                            .iter()
                            .map(|policy| format!(
                                "{} {} ({})",
                                policy.layer.as_str(),
                                policy.outcome.as_str(),
                                policy.reason_code
                            ))
                            .collect::<Vec<_>>()
                            .join("; ")
                    ));
                }
                if let Some(decision) = &entry.decision {
                    lines.push(burin_tui_util::localized_format!(
                        "  Decision: {} by {} ({})",
                        decision.outcome.as_str(),
                        decision.decider.as_str(),
                        decision.reason_code
                    ));
                }
                if let Some(disclosure) = &entry.disclosure {
                    lines.push(burin_tui_util::localized_format!(
                        "  Disclosed: {} to {} for {}",
                        disclosure
                            .field_classes
                            .iter()
                            .map(|field| field.as_str())
                            .collect::<Vec<_>>()
                            .join(", "),
                        disclosure.recipient,
                        disclosure.purpose
                    ));
                }
                lines.push(
                    match (
                        entry.dispatch.attempted,
                        entry.dispatch.adapter_id.as_deref(),
                    ) {
                        (true, Some(adapter)) => burin_tui_util::localized_format!(
                            "  Dispatch: attempted via {adapter}",
                            adapter = adapter
                        ),
                        (false, Some(adapter)) => burin_tui_util::localized_format!(
                            "  Dispatch: not attempted via {adapter}",
                            adapter = adapter
                        ),
                        (true, None) => {
                            burin_tui_util::localization::translate("  Dispatch: attempted")
                                .to_string()
                        }
                        (false, None) => {
                            burin_tui_util::localization::translate("  Dispatch: not attempted")
                                .to_string()
                        }
                    },
                );
                if let Some(reconciliation) = &entry.reconciliation {
                    lines.push(if reconciliation.attempted {
                        burin_tui_util::localized_format!(
                            "  Reconciliation: {status} (attempted)",
                            status = reconciliation.status.as_str()
                        )
                    } else {
                        burin_tui_util::localized_format!(
                            "  Reconciliation: {status} (not needed)",
                            status = reconciliation.status.as_str()
                        )
                    });
                }
                lines.push(burin_tui_util::localized_format!(
                    "  Requested by: {}",
                    requester_label(
                        entry.requester.agent_id.as_deref(),
                        entry.requester.model_provider.as_deref(),
                        entry.requester.model_id.as_deref(),
                        entry.requester.session_id.as_deref(),
                    )
                ));
            }
            ActivityEntry::ToolPermission(entry) => {
                lines.push(burin_tui_util::localized_format!(
                    "- [permission] {} by {}, {} ({}/{})",
                    entry.outcome.as_str(),
                    entry.decider.as_str(),
                    entry.tool_name,
                    entry.scope.tool_kind.as_str(),
                    entry.scope.side_effect.as_str()
                ));
                lines.push(burin_tui_util::localized_format!(
                    "  When: {}",
                    format_activity_time(i128::from(entry.occurred_at_ms))
                ));
                if !entry.policy_evaluations.is_empty() {
                    lines.push(burin_tui_util::localized_format!(
                        "  Policy: {}",
                        entry
                            .policy_evaluations
                            .iter()
                            .map(|policy| format!(
                                "{} {}{}",
                                policy.layer.as_str(),
                                policy.outcome.as_str(),
                                policy
                                    .rule_id
                                    .as_ref()
                                    .map(|rule| format!(" ({rule})"))
                                    .unwrap_or_default()
                            ))
                            .collect::<Vec<_>>()
                            .join("; ")
                    ));
                }
                if let Some(grant) = &entry.grant {
                    lines.push(burin_tui_util::localized_format!(
                        "  Grant evidence: {} until {}, reusable: {}",
                        grant.scope.as_str(),
                        grant.expires.as_str(),
                        if grant.reusable {
                            burin_tui_util::localization::translate("yes")
                        } else {
                            burin_tui_util::localization::translate("no")
                        }
                    ));
                }
                lines.push(burin_tui_util::localized_format!(
                    "  Requested by: {}",
                    requester_label(
                        entry.requester.agent_id.as_deref(),
                        entry.requester.model_provider.as_deref(),
                        entry.requester.model_id.as_deref(),
                        Some(&entry.requester.session_id),
                    )
                ));
            }
        }
    }
    lines.join("\n")
}

fn amount_state_label(status: &str) -> &'static str {
    match status {
        "confirmed" => burin_tui_util::localization::translate("committed"),
        "reconciliation_required" => {
            burin_tui_util::localization::translate("pending reconciliation")
        }
        "dispatch_pending" => burin_tui_util::localization::translate("approved"),
        _ => burin_tui_util::localization::translate("proposed"),
    }
}

fn format_activity_time(milliseconds: i128) -> String {
    milliseconds
        .checked_mul(1_000_000)
        .and_then(|nanoseconds| OffsetDateTime::from_unix_timestamp_nanos(nanoseconds).ok())
        .and_then(|timestamp| timestamp.format(&Rfc3339).ok())
        .unwrap_or_else(|| {
            burin_tui_util::localized_format!(
                "{milliseconds} ms since Unix epoch",
                milliseconds = milliseconds
            )
        })
}

fn requester_label(
    agent_id: Option<&str>,
    provider: Option<&str>,
    model: Option<&str>,
    session_id: Option<&str>,
) -> String {
    let mut parts = Vec::new();
    if let Some(agent_id) = agent_id {
        parts.push(burin_tui_util::localized_format!(
            "agent {agent_id}",
            agent_id = agent_id
        ));
    }
    if provider.is_some() || model.is_some() {
        parts.push(burin_tui_util::localized_format!(
            "model {}/{}",
            provider.unwrap_or(burin_tui_util::localization::translate("unknown")),
            model.unwrap_or(burin_tui_util::localization::translate("unknown"))
        ));
    }
    if let Some(session_id) = session_id {
        parts.push(burin_tui_util::localized_format!(
            "session {session_id}",
            session_id = session_id
        ));
    }
    if parts.is_empty() {
        burin_tui_util::localization::translate("local actor").to_string()
    } else {
        burin_tui_util::metadata_line::join_metadata(&parts)
    }
}

fn render_spend(value: &SpendSummary, days: i64) -> String {
    if value.totals.is_empty() {
        return burin_tui_util::localized_format!(
            "No confirmed external spend in the last {days} days.",
            days = days
        );
    }
    let mut lines = vec![burin_tui_util::localized_format!(
        "Confirmed external spend in the last {days} days:",
        days = days
    )];
    for total in &value.totals {
        lines.push(burin_tui_util::localized_format!(
            "- {} {}; confirmed actions: {}",
            safety::format_minor(total.amount_minor),
            total.currency,
            total.confirmed_actions
        ));
    }
    lines.join("\n")
}

use super::safety;

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_external_actions::{RecordRequest, SpendTotal};
    use burin_tui_protocol::HarnToolPermissionActivityRecord;
    use serde_json::json;

    #[test]
    fn activity_is_plain_language_and_marks_test_actions() {
        let rendered = render_activity(&LedgerView {
            schema: "burin.activity.v1",
            entries: vec![ActivityEntry::ExternalAction(Box::new(
                serde_json::from_value::<RecordRequest>(json!({"activity": {
                    "schema": "harn.external_action_activity.v1",
                    "kind": "external_action",
                    "id": "activity-1",
                    "action_id": "action-1",
                    "intent_fingerprint": "sha256:1",
                    "provider": "duffel",
                    "capability": "flights.book",
                    "operation": "orders.create",
                    "environment": "test",
                    "summary": "Reserve the selected itinerary",
                    "external_spend": {"currency": "USD", "amount_minor": 52340},
                    "status": "confirmed",
                    "updated_at_ms": 1,
                    "requester": {
                        "actor": {"kind": "user", "id": "local"},
                        "agent_id": "assistant", "session_id": "session-1"
                    },
                    "policy_evaluations": [{
                        "layer": "managed_policy", "outcome": "allowed",
                        "reason_code": "test_mode_allowed"
                    }],
                    "decision": {
                        "outcome": "approved", "decider": "person", "decided_at_ms": 1,
                        "reason_code": "approved_exact_action"
                    },
                    "dispatch": {"attempted": true, "adapter_id": "duffel-test"},
                    "reconciliation": {"attempted": false, "status": "not_needed"}
                }}))
                .unwrap()
                .activity,
            ))],
        });
        assert!(rendered.contains("[test] confirmed, committed 523.40 USD"));
        assert!(rendered.contains("When: 1970-01-01T00:00:00.001Z"));
        assert!(rendered.contains("Reserve the selected itinerary"));
        assert!(rendered.contains("Decision: approved by person"));
        assert!(rendered.contains("Dispatch: attempted via duffel-test"));
    }

    #[test]
    fn activity_amount_wording_distinguishes_proposed_and_uncertain_commitments() {
        assert_eq!(amount_state_label("proposed"), "proposed");
        assert_eq!(amount_state_label("denied"), "proposed");
        assert_eq!(amount_state_label("dispatch_pending"), "approved");
        assert_eq!(
            amount_state_label("reconciliation_required"),
            "pending reconciliation"
        );
        assert_eq!(amount_state_label("confirmed"), "committed");
    }

    #[test]
    fn permission_history_explains_decider_and_non_reusable_grant_evidence() {
        let permission: HarnToolPermissionActivityRecord = serde_json::from_value(json!({
            "schema": "harn.tool_permission_activity.v1", "kind": "tool_permission",
            "id": "permission-1", "request_id": "request-1", "tool_name": "write_file",
            "scope": {"tool_kind": "edit", "side_effect": "workspace_write", "capabilities": ["fs.write"]},
            "outcome": "approved", "decider": "person", "policy_evaluations": [],
            "grant": {"scope": "once", "expires": "after_dispatch", "reusable": false},
            "requester": {"session_id": "session-1"}, "occurred_at_ms": 1
        })).unwrap();
        let rendered = render_activity(&LedgerView {
            schema: "burin.activity.v1",
            entries: vec![ActivityEntry::ToolPermission(Box::new(permission))],
        });
        assert!(rendered.contains("[permission] approved by person"));
        assert!(rendered.contains("When: 1970-01-01T00:00:00.001Z"));
        assert!(rendered.contains("reusable: no"));
    }

    #[test]
    fn spend_distinguishes_money_from_model_cost() {
        let rendered = render_spend(
            &SpendSummary {
                schema: "burin.external_action_spend_summary.v1",
                since_ms: 0,
                totals: vec![SpendTotal {
                    currency: "USD".into(),
                    amount_minor: 105_099,
                    confirmed_actions: 2,
                }],
            },
            30,
        );
        assert_eq!(
            rendered,
            "Confirmed external spend in the last 30 days:\n- 1050.99 USD; confirmed actions: 2"
        );
    }
}
