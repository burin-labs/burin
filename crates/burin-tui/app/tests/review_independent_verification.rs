//! Parallel review checks must read their own source and return both votes.

mod common;

use serde_json::{json, Value};

use common::{git, run_headless_with_env, AGENT_TEST_TIMEOUT_SECONDS};

#[derive(Clone, Copy)]
enum CheckerCase {
    Confirmed,
    MissingSeverity,
    InvalidSecondVote,
    Refuted,
    ProviderThrow,
}

fn check_review(case: CheckerCase) {
    let provider_throw = matches!(case, CheckerCase::ProviderThrow);
    let refuted = matches!(case, CheckerCase::Refuted);
    let fail_second_vote = matches!(case, CheckerCase::InvalidSecondVote);
    let expression = if refuted {
        "sum(xs) + 0"
    } else {
        "sum(xs) - 1"
    };
    let project = tempfile::tempdir().expect("review workspace");
    let root = project.path();
    git(root, &["init", "-q"]);
    std::fs::write(
        root.join("lib.harn"),
        format!("fn total(xs: list<int>) -> int {{\n  return {expression}\n}}\n// CHECKER_FILE_READ_12345\n"),
    )
    .expect("source");
    git(root, &["add", "lib.harn"]);
    let diff = root.join("change.diff");
    std::fs::write(&diff, format!("diff --git a/lib.harn b/lib.harn\n--- a/lib.harn\n+++ b/lib.harn\n@@ -1,3 +1,3 @@\n fn total(xs: list<int>) -> int {{\n-  return sum(xs)\n+  return {expression}\n }}\n"))
        .expect("diff without the read witness");
    let mut tape = vec![
        json!({"schemaVersion": 1, "strictScopes": true}),
        json!({
        "id": "main", "scope": "agent.main", "consume": "once", "match": "*", "text": "Recording the review.",
            "tool_calls": [{"name": "emit_review", "arguments": {
                "findings": [{"file": "lib.harn", "rule": "total-off-by-one", "quote": format!("return {expression}"),
                    "claim": "An invoice totaling 10 reports 9. Return the sum directly.",
                    "severity": "issue", "blocking": false, "attribution": {
                        "cause": "change_caused", "reason": "The edit subtracts one from every total.",
                        "evidence": "The changed return expression subtracts one.",
                        "change": {"file": "lib.harn", "removed_line": "  return sum(xs)",
                            "added_line": format!("  return {expression}")}}}],
                "resolutions": [], "summary": "The changed total is incorrect.",
                "approach": "The change alters the total calculation."}}]
        }),
    ];
    if matches!(case, CheckerCase::MissingSeverity) {
        tape[1]["tool_calls"][0]["arguments"]["findings"][0]
            .as_object_mut()
            .expect("candidate")
            .remove("severity");
    }
    if provider_throw {
        tape[1]["tool_calls"][0]["arguments"]["findings"] = json!([{
            "claim": "The changed total loses one unit.", "severity": "issue",
        }]);
        tape.push(json!({
            "id": "provider-throw", "scope": "agent.main", "consume": "sticky", "match": "*",
            "error": {"category": "generic", "message": "provider failed mid-review"},
        }));
    }
    if fail_second_vote {
        tape.push(
            json!({"id": "failed-vote", "scope": "review.verifier", "consume": "sticky",
            "match": "*Independent check 2 of 2*", "text": "{}"}),
        );
    }
    tape.extend([
        json!({"id": "verifier-result", "scope": "review.verifier", "consume": "sticky",
            "match": "*CHECKER_FILE_READ_12345*", "text": json!({"verdict": if refuted { "refuted" } else { "confirmed" },
                "change_caused": !refuted, "breaks": !refuted,
                "reason": if refuted { "jobs.<job_id>.defaults.run is a literal example; adding zero preserves every total." } else { "The changed return expression subtracts one from every total." },
                "evidence_quote": format!("return {expression}")}).to_string()}),
        json!({"id": "verifier-read", "scope": "review.verifier", "consume": "sticky", "match": "*",
            "text": "Reading the changed implementation.",
            "tool_calls": [{"name": "look", "arguments": {
                "file": "lib.harn", "intent": "read", "offset": 1, "limit": 10}}]}),
    ]);
    let mock = root.join("review.jsonl");
    let lines = tape
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    std::fs::write(&mock, lines).expect("scoped tape");
    let receipt = root.join("receipt.json");
    let (stdout, code) = run_headless_with_env(
        root,
        &[
            "--print-json",
            "agent",
            "--from-diff",
            diff.to_str().unwrap(),
            "--mode",
            "review",
            "--receipt",
            receipt.to_str().unwrap(),
            "--task",
            "Review the changed invoice total.",
            "--model",
            "openai:gpt-5.6-luna",
            "--effort",
            "high",
            "--approve",
            "auto",
            "--workspace-as-data",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--llm-mock",
            mock.to_str().unwrap(),
        ],
        None,
        &[
            ("OPENAI_API_KEY", "fixture-only".to_string()),
            ("ANTHROPIC_API_KEY", "fixture-only".to_string()),
            (
                "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
                json!({"review_verifier_model": "claude-opus-5-5",
            "review_verifier_provider": "anthropic", "review_verifier_effort": "high"})
                .to_string(),
            ),
        ],
    );
    if provider_throw {
        assert_ne!(code, 0, "a provider throw remains a failure: {stdout}");
    } else {
        assert_eq!(code, 0, "review must reach its terminal receipt: {stdout}");
    }
    let envelope: Value = serde_json::from_str(stdout.trim()).expect("terminal envelope");
    assert_eq!(envelope["completed"], !provider_throw, "{envelope}");
    assert_finalized_budget(&envelope);
    let receipt: Value = serde_json::from_slice(&std::fs::read(receipt).expect("receipt"))
        .expect("structured receipt");
    if provider_throw {
        assert_eq!(receipt["partial"], true);
        assert_eq!(receipt["terminal"], "provider_error");
        assert!(
            receipt["rejected"]
                .as_array()
                .unwrap()
                .iter()
                .any(|finding| { finding["claim"] == "The changed total loses one unit." }),
            "staged content survives the throw: {receipt}"
        );
        assert!(envelope["budget_ending_ceiling"].is_null());
        return;
    }
    assert_eq!(
        receipt["counts"]["total"],
        if refuted { 0 } else { 1 },
        "the proposed finding must be reached"
    );
    if fail_second_vote {
        assert_eq!(
            receipt["counts"]["blocking"], 0,
            "one failed child cannot confirm a defect"
        );
        assert_eq!(
            receipt["counts"]["unverified"], 1,
            "a failed vote stays visible"
        );
    } else {
        let tools = envelope["transcript"]["tool_calls"]
            .as_array()
            .expect("tool transcript");
        let reads: Vec<_> = tools.iter().filter(|tool| tool["name"] == "look").collect();
        assert_eq!(
            reads.len(),
            2,
            "both independent checkers must reach the file read"
        );
        for read in reads {
            assert!(
                read["output"]["text"]
                    .as_str()
                    .unwrap_or_default()
                    .contains("CHECKER_FILE_READ_12345"),
                "each conversation must receive its own copy of the source: {read}"
            );
        }
        if refuted {
            assert_eq!(receipt["findings"], json!([]));
            assert_eq!(receipt["refuted"].as_array().unwrap().len(), 1);
            assert_eq!(receipt["refuted"][0]["reason"], "jobs.<job_id>.defaults.run is a literal example; adding zero preserves every total.");
            assert_eq!(receipt["counts"]["blocking"], 0);
            assert_eq!(receipt["counts"]["verified"], 0);
            assert_eq!(receipt["counts"]["unverified"], 0);
            return;
        }
        assert_eq!(
            receipt["counts"]["blocking"], 0,
            "two validated confirmations are readings of the same code, not evidence: they cannot make a finding block"
        );
        assert_eq!(receipt["findings"][0]["verified"], false);
        assert_eq!(receipt["findings"][0]["evidence_kind"], "none");
    }
}

fn assert_finalized_budget(envelope: &Value) {
    let path = envelope["conversation_artifacts"]["run_record"]
        .as_str()
        .expect("canonical record path");
    let record: Value =
        serde_json::from_slice(&std::fs::read(path).expect("finalized record")).unwrap();
    assert_eq!(record["id"], envelope["session_id"]);
    assert_eq!(envelope["harn_run_record_path"], path);
    let budget = &record["metadata"]["adaptive_budget"];
    assert!(
        budget.is_object(),
        "the actual loop must report its budget: {record}"
    );
    assert!(budget["decisions"].is_array());
    assert!(budget["final_limit"]
        .as_u64()
        .is_some_and(|limit| limit > 0));
    assert_eq!(envelope["budget_decisions_source"], "harn_run_record");
    assert_eq!(envelope["adaptive_budget"], *budget);
    assert_eq!(envelope["budget_decisions"], budget["decisions"]);
    let expected = if record["metadata"]["terminal"]["kind"] == "policy_budget" {
        record["metadata"]["terminal"]["reason"].clone()
    } else {
        Value::Null
    };
    assert_eq!(envelope["budget_ending_ceiling"], expected);
}

#[test]
fn a_thrown_review_publishes_finalized_budget_without_losing_its_partial_receipt() {
    check_review(CheckerCase::ProviderThrow);
}

#[test]
fn parallel_checkers_receive_source_and_confirm_the_changed_defect() {
    check_review(CheckerCase::Confirmed);
}

#[test]
fn independently_confirmed_defect_withholds_when_the_lead_omits_severity() {
    check_review(CheckerCase::MissingSeverity);
}

#[test]
fn failed_checker_does_not_count_as_confirmation() {
    check_review(CheckerCase::InvalidSecondVote);
}

#[test]
fn refuted_candidate_is_removed_and_its_exact_reason_is_auditable() {
    check_review(CheckerCase::Refuted);
}
