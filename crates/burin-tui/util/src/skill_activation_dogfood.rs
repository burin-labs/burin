use serde_json::Value;

pub(crate) fn render_dogfood(payload: &Value) -> String {
    if let Some(error) = payload.get("error").and_then(Value::as_str) {
        return format!("Skill dogfood failed: {error}");
    }
    if let Some(stdout) = payload.get("stdout").and_then(Value::as_str) {
        if !stdout.trim().is_empty() {
            return stdout.to_string();
        }
    }
    if let Some(text) = payload.as_str() {
        return text.to_string();
    }
    if payload.get("kind").and_then(Value::as_str) == Some("skill_dogfood_report") {
        return render_dogfood_json_report(payload);
    }
    serde_json::to_string_pretty(payload).unwrap_or_else(|_| payload.to_string())
}

fn render_dogfood_json_report(payload: &Value) -> String {
    let summary = payload.get("summary").unwrap_or(&Value::Null);
    let live_summary = payload
        .get("live_model_trials_summary")
        .unwrap_or(&Value::Null);
    let evidence = payload.get("evidence_index").unwrap_or(&Value::Null);
    let deterministic = evidence.get("deterministic").unwrap_or(&Value::Null);
    let headless = evidence.get("headless").unwrap_or(&Value::Null);
    let summary_status = summary
        .get("status")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    let live_status = live_summary
        .get("status")
        .and_then(Value::as_str)
        .unwrap_or("skipped");
    let inferred_status = if summary_status != "pass" || live_status == "fail" {
        "fail"
    } else {
        summary_status
    };
    let overall_status = evidence
        .get("overall_status")
        .and_then(Value::as_str)
        .unwrap_or(inferred_status);
    let mut lines = vec![
        "Skill dogfood report".to_string(),
        format!("Status: `{overall_status}`"),
        format!(
            "Fixtures: {}/{} passing.",
            value_usize(summary, "passed"),
            value_usize(summary, "total")
        ),
        format!(
            "Card tokens: mean {}, max {}.",
            value_usize(summary, "mean_card_tokens"),
            value_usize(summary, "max_card_tokens")
        ),
        format!(
            "Headless probes: `{}` ({}/{} passing).",
            headless
                .get("status")
                .and_then(Value::as_str)
                .or_else(|| live_summary.get("status").and_then(Value::as_str))
                .unwrap_or("skipped"),
            value_usize_with_fallback(headless, live_summary, "passed"),
            value_usize_with_fallback(headless, live_summary, "total")
        ),
    ];
    if evidence.is_object() {
        lines.push(format!(
            "Evidence: card budget {}/{}, within budget `{}`.",
            value_usize_with_fallback(deterministic, summary, "max_card_tokens"),
            value_usize(deterministic, "card_budget_tokens"),
            deterministic
                .get("within_card_budget")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        ));
    }
    if value_usize_with_fallback(headless, live_summary, "total") > 0 {
        lines.push(format!(
            "Headless evidence: load_skill {}/{}, session stores {}/{}, canonical events {}.",
            value_usize(headless, "load_skill_events_seen"),
            value_usize_with_fallback(headless, live_summary, "total"),
            value_usize(headless, "session_stores_readable"),
            value_usize_with_fallback(headless, live_summary, "total"),
            value_usize(headless, "session_events")
        ));
        lines.push(format!(
            "Usage/cache: {} in, {} out, cache {}/{}, evidence JSON tokens {}.",
            value_usize_with_fallback(headless, live_summary, "input_tokens"),
            value_usize_with_fallback(headless, live_summary, "output_tokens"),
            value_usize_with_fallback(headless, live_summary, "cache_read_tokens"),
            value_usize_with_fallback(headless, live_summary, "cache_write_tokens"),
            value_usize_with_fallback(headless, live_summary, "estimated_context_tokens")
        ));
        if let Some(buckets) = headless
            .get("prompt_cache_observations")
            .filter(|value| value.is_object())
        {
            lines.push(format!(
                "Prompt cache: effective {}, supported miss {}, unsupported zero {}, unknown zero {}, no prompt {}.",
                value_usize(buckets, "cache_effective_run_count"),
                value_usize(buckets, "cache_supported_miss_run_count"),
                value_usize(buckets, "cache_unsupported_zero_read_run_count"),
                value_usize(buckets, "cache_support_unknown_zero_read_run_count"),
                value_usize(buckets, "cache_no_prompt_tokens_run_count")
            ));
        }
        if let Some(repeat_probe) = headless
            .get("prompt_cache_repeat_probe")
            .filter(|value| value.is_object())
        {
            lines.push(render_prompt_cache_repeat_probe(repeat_probe));
        }
        let cache_warnings = headless
            .get("prompt_cache_warnings")
            .map(value_as_failure_array)
            .unwrap_or_default();
        if !cache_warnings.is_empty() {
            lines.push(format!(
                "Prompt cache warnings: {}.",
                inline_names(&cache_warnings)
            ));
        }
        lines.push(format!(
            "Transcript quality: {}/{} passing.",
            value_usize(headless, "transcript_quality_passed"),
            value_usize_with_fallback(headless, live_summary, "total")
        ));
        let transcript_failures = headless
            .get("transcript_quality_failures")
            .map(value_as_failure_array)
            .unwrap_or_default();
        if !transcript_failures.is_empty() {
            lines.push(format!(
                "Transcript quality failures: {}.",
                inline_names(&transcript_failures)
            ));
        }
        let transcript_warnings = headless
            .get("transcript_quality_warnings")
            .map(value_as_failure_array)
            .unwrap_or_default();
        if !transcript_warnings.is_empty() {
            lines.push(format!(
                "Transcript quality warnings: {}.",
                inline_names(&transcript_warnings)
            ));
        }
    }
    if let Some(failures) = payload
        .get("summary")
        .and_then(|summary| summary.get("failures"))
        .map(value_as_string_array)
        .filter(|failures| !failures.is_empty())
    {
        lines.push(format!("Fixture failures: {}.", inline_names(&failures)));
    }
    let headless_failures = headless
        .get("failures")
        .or_else(|| live_summary.get("failures"))
        .map(value_as_failure_array)
        .unwrap_or_default();
    if !headless_failures.is_empty() {
        lines.push(format!(
            "Headless failures: {}.",
            inline_names(&headless_failures)
        ));
    }
    if let Some(work_root) = payload.get("work_root").and_then(Value::as_str) {
        lines.push(format!("Work root: {work_root}"));
    }
    if let Some(artifact_dirs) = headless
        .get("artifact_dirs")
        .map(value_as_string_array)
        .filter(|dirs| !dirs.is_empty())
    {
        lines.push(format!(
            "Headless artifacts: {}.",
            inline_names(&artifact_dirs)
        ));
    }
    let artifact_file_summaries = headless
        .get("artifact_files")
        .map(value_as_artifact_file_summaries)
        .unwrap_or_default();
    if !artifact_file_summaries.is_empty() {
        lines.push("Headless artifact files:".to_string());
        lines.extend(
            artifact_file_summaries
                .into_iter()
                .map(|summary| format!("  - {summary}")),
        );
    }
    if let Some(artifacts) = payload.get("report_artifacts") {
        if let Some(markdown_path) = artifacts
            .get("report_markdown_path")
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
        {
            lines.push(format!("Markdown report: {markdown_path}"));
        }
        if let Some(json_path) = artifacts
            .get("report_json_path")
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
        {
            lines.push(format!("JSON report: {json_path}"));
        }
    }
    lines.join("\n")
}

fn render_prompt_cache_repeat_probe(probe: &Value) -> String {
    let warnings = probe
        .get("warnings")
        .map(value_as_string_array)
        .unwrap_or_default();
    let warning_suffix = if warnings.is_empty() {
        String::new()
    } else {
        format!(", warnings {}", inline_names(&warnings))
    };
    format!(
        "Prompt cache repeat: `{}` live {}, repeat {}, stable project `{}`, effective-after-first {}{}.",
        probe
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("unknown"),
        value_usize(probe, "live_runs"),
        value_usize(probe, "max_trial_total"),
        probe
            .get("stable_project_root")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        value_usize(probe, "cache_effective_after_first"),
        warning_suffix
    )
}

fn value_usize(payload: &Value, key: &str) -> usize {
    payload.get(key).and_then(Value::as_u64).unwrap_or(0) as usize
}

fn value_usize_with_fallback(primary: &Value, fallback: &Value, key: &str) -> usize {
    primary
        .get(key)
        .and_then(Value::as_u64)
        .or_else(|| fallback.get(key).and_then(Value::as_u64))
        .unwrap_or(0) as usize
}

fn value_as_string_array(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|values| {
            values
                .iter()
                .filter_map(Value::as_str)
                .filter(|value| !value.trim().is_empty())
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default()
}

fn value_as_artifact_file_summaries(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|values| {
            values
                .iter()
                .filter_map(|item| {
                    let id = non_empty_field(item, "id").unwrap_or("headless");
                    let label = if let Some(mode) = non_empty_field(item, "mode") {
                        format!("`{id}` ({mode})")
                    } else {
                        format!("`{id}`")
                    };
                    let fields = [
                        ("session store", "session_store_path"),
                        ("llm", "llm_artifact_path"),
                    ]
                    .iter()
                    .filter_map(|(label, key)| {
                        non_empty_field(item, key).map(|path| format!("{label} `{path}`"))
                    })
                    .collect::<Vec<_>>();
                    if fields.is_empty() {
                        None
                    } else {
                        Some(format!("{label}: {}", fields.join(", ")))
                    }
                })
                .collect()
        })
        .unwrap_or_default()
}

fn non_empty_field<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn value_as_failure_array(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|values| {
            values
                .iter()
                .filter_map(|value| {
                    if let Some(text) = value.as_str() {
                        return Some(text.to_string());
                    }
                    let id = value.get("id").and_then(Value::as_str)?;
                    if let Some(warning) = value.get("warning").and_then(Value::as_str) {
                        return Some(format!("{id}: {warning}"));
                    }
                    let failures = value
                        .get("failures")
                        .map(value_as_string_array)
                        .unwrap_or_default();
                    if failures.is_empty() {
                        Some(id.to_string())
                    } else {
                        Some(format!("{id}: {}", failures.join("+")))
                    }
                })
                .filter(|value| !value.trim().is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn inline_names(values: &[String]) -> String {
    values
        .iter()
        .map(|value| format!("`{value}`"))
        .collect::<Vec<_>>()
        .join(", ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn render_dogfood_prefers_harn_stdout_report() {
        let notice = render_dogfood(&json!({
            "exit_code": 0,
            "stdout": "# Skill Dogfood Report\n\n- Status: `pass`\n",
            "stderr": ""
        }));

        assert!(notice.starts_with("# Skill Dogfood Report"));
        assert!(notice.contains("Status: `pass`"));
    }

    #[test]
    fn render_dogfood_summarizes_json_report() {
        let notice = render_dogfood(&json!({
            "kind": "skill_dogfood_report",
            "work_root": "/tmp/dogfood",
            "summary": {
                "status": "pass",
                "passed": 7,
                "total": 7,
                "mean_card_tokens": 315,
                "max_card_tokens": 676
            },
            "live_model_trials_summary": {
                "status": "pass",
                "passed": 1,
                "total": 1
            },
            "report_artifacts": {
                "report_markdown_path": "/tmp/dogfood/report.md",
                "report_json_path": "/tmp/dogfood/report.json"
            }
        }));

        assert!(notice.contains("Skill dogfood report"));
        assert!(notice.contains("Fixtures: 7/7 passing."));
        assert!(notice.contains("Headless probes: `pass` (1/1 passing)."));
        assert!(notice.contains("Markdown report: /tmp/dogfood/report.md"));
        assert!(notice.contains("JSON report: /tmp/dogfood/report.json"));
    }

    #[test]
    fn render_dogfood_surfaces_failure_ids() {
        let notice = render_dogfood(&json!({
            "kind": "skill_dogfood_report",
            "summary": {
                "status": "fail",
                "passed": 6,
                "total": 7,
                "failures": ["multi-shell-dotfiles"],
                "mean_card_tokens": 315,
                "max_card_tokens": 676
            },
            "live_model_trials_summary": {
                "status": "fail",
                "passed": 0,
                "total": 1,
                "failures": ["load_skill_event_missing"]
            }
        }));

        assert!(notice.contains("Fixture failures: `multi-shell-dotfiles`."));
        assert!(notice.contains("Headless failures: `load_skill_event_missing`."));
    }

    #[test]
    fn render_dogfood_uses_evidence_index_overall_status() {
        let notice = render_dogfood(&json!({
            "kind": "skill_dogfood_report",
            "summary": {
                "status": "pass",
                "passed": 7,
                "total": 7,
                "mean_card_tokens": 315,
                "max_card_tokens": 676
            },
            "live_model_trials_summary": {
                "status": "fail",
                "passed": 0,
                "total": 1
            },
            "evidence_index": {
                "overall_status": "fail",
                "deterministic": {
                    "status": "pass",
                    "max_card_tokens": 676,
                    "card_budget_tokens": 900,
                    "within_card_budget": true
                },
                "headless": {
                    "status": "fail",
                    "passed": 0,
                    "total": 1,
                    "failures": [{"id": "zsh-worktree-agent-rules", "failures": ["load_skill_body_not_observed"]}],
                    "load_skill_events_seen": 0,
                    "session_stores_readable": 1,
                    "session_events": 2,
                    "input_tokens": 3200,
                    "output_tokens": 12,
                    "cache_read_tokens": 1000,
                    "cache_write_tokens": 200,
                    "prompt_cache_observations": {
                        "cache_effective_run_count": 1,
                        "cache_supported_miss_run_count": 0,
                        "cache_unsupported_zero_read_run_count": 0,
                        "cache_support_unknown_zero_read_run_count": 0,
                        "cache_no_prompt_tokens_run_count": 0
                    },
                    "prompt_cache_repeat_probe": {
                        "status": "pass",
                        "live_runs": 2,
                        "max_trial_total": 2,
                        "stable_project_root": true,
                        "cache_effective_after_first": 1,
                        "warnings": []
                    },
                    "prompt_cache_warnings": [
                        {"id": "zsh-worktree-agent-rules", "warning": "prompt_cache_supported_but_zero_read"}
                    ],
                    "transcript_quality_passed": 0,
                    "transcript_quality_failures": [
                        {"id": "zsh-worktree-agent-rules", "failures": ["assistant_missing_expected_answer_markers"]}
                    ],
                    "transcript_quality_warnings": [
                        {"id": "zsh-worktree-agent-rules", "warning": "live_llm_artifact_missing_done_marker"}
                    ],
                    "estimated_context_tokens": 450,
                    "artifact_dirs": ["/tmp/headless"],
                    "artifact_files": [
                        {
                            "id": "zsh-worktree-agent-rules",
                            "mode": "mock",
                            "session_store_path": "/tmp/headless/.harn/session-store.sqlite",
                            "llm_artifact_path": "/tmp/headless/llm-mock.jsonl"
                        }
                    ]
                }
            }
        }));

        assert!(notice.contains("Status: `fail`"));
        assert!(notice.contains("Evidence: card budget 676/900, within budget `true`."));
        assert!(notice.contains(
            "Headless evidence: load_skill 0/1, session stores 1/1, canonical events 2."
        ));
        assert!(notice.contains("Usage/cache: 3200 in, 12 out, cache 1000/200"));
        assert!(notice.contains("Prompt cache: effective 1, supported miss 0"));
        assert!(notice.contains(
            "Prompt cache repeat: `pass` live 2, repeat 2, stable project `true`, effective-after-first 1."
        ));
        assert!(notice.contains(
            "Prompt cache warnings: `zsh-worktree-agent-rules: prompt_cache_supported_but_zero_read`."
        ));
        assert!(notice.contains("Transcript quality: 0/1 passing."));
        assert!(notice.contains(
            "Transcript quality failures: `zsh-worktree-agent-rules: assistant_missing_expected_answer_markers`."
        ));
        assert!(notice.contains(
            "Transcript quality warnings: `zsh-worktree-agent-rules: live_llm_artifact_missing_done_marker`."
        ));
        assert!(notice.contains(
            "Headless failures: `zsh-worktree-agent-rules: load_skill_body_not_observed`."
        ));
        assert!(notice.contains("Headless artifacts: `/tmp/headless`."));
        assert!(notice.contains("Headless artifact files:"));
        assert!(notice.contains(
            "`zsh-worktree-agent-rules` (mock): session store `/tmp/headless/.harn/session-store.sqlite`, llm `/tmp/headless/llm-mock.jsonl`"
        ));
    }
}
