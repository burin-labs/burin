use serde_json::json;

use super::*;

fn run_event(command: &str, intent: &str, exit_code: i64, text: &str) -> Value {
    json!({
        "tool_name": "run",
        "status": if exit_code == 0 { "completed" } else { "failed" },
        "raw_output": {
            "data": {"run_outcome": {
                "command": command,
                "intent": intent,
                "exit_code": exit_code,
                "command_status": if exit_code == 0 { "succeeded" } else { "failed" },
            }},
            "text": text,
        },
    })
}

fn completed(events: Vec<Value>) -> Value {
    json!({
        "end_reason": "completed",
        "terminal": {"kind": "natural"},
        "tool_call_events": events,
        "usage": {"total_cost_usd": 0.02},
    })
}

/// One commit on the worker branch, unless the case measures its own.
fn status_of(envelope: Option<&Value>, facts: WorkerFacts) -> (WorkerStatus, String) {
    let facts = WorkerFacts {
        diff: facts.diff.clone().or(Some(DiffStat {
            files_changed: 1,
            commits: 1,
            ..DiffStat::default()
        })),
        ..facts
    };
    let result = classify(envelope, facts);
    (result.status, result.reason)
}

/// The falsifier for the coordinator's ledger: nothing without evidence reads
/// as `done`, whether the worker wrote no envelope, an empty one, or a
/// completed one that ran no check.
#[test]
fn a_result_without_evidence_is_never_done() {
    let empty = json!({});
    let no_checks = completed(vec![run_event("git push", "", 0, "pushed")]);
    let cases = [
        (None, WorkerStatus::Failed, "no_result_envelope"),
        (Some(&empty), WorkerStatus::Failed, "no_result_envelope"),
        (
            Some(&no_checks),
            WorkerStatus::Unverified,
            "no_check_evidence",
        ),
    ];
    for (envelope, status, reason) in cases {
        assert_eq!(
            status_of(envelope, WorkerFacts::default()),
            (status, reason.to_string()),
            "{envelope:?}"
        );
    }
}

#[test]
fn the_latest_run_of_each_check_decides() {
    let fixed = completed(vec![
        run_event("cargo test", "test", 101, ""),
        run_event("cargo test", "test", 0, ""),
    ]);
    assert_eq!(
        status_of(Some(&fixed), WorkerFacts::default()).0,
        WorkerStatus::Done
    );

    let regressed = completed(vec![
        run_event("cargo test", "test", 0, ""),
        run_event("cargo test", "test", 101, ""),
    ]);
    assert_eq!(
        status_of(Some(&regressed), WorkerFacts::default()),
        (WorkerStatus::Failed, "check_failed".to_string())
    );

    // A declared verify command counts without an intent; an unrelated
    // command never does.
    let declared = completed(vec![run_event("make check", "", 0, "")]);
    let facts = WorkerFacts {
        verify_command: Some("make check".to_string()),
        ..WorkerFacts::default()
    };
    assert_eq!(status_of(Some(&declared), facts).0, WorkerStatus::Done);
}

#[test]
fn a_typed_test_outcome_outranks_the_exit_code() {
    let with_tests = |status: &str, execution: &str| {
        let mut event = run_event("cargo test", "test", 0, "");
        event["raw_output"]["data"]["test_outcome"] =
            json!({"status": status, "execution": execution});
        completed(vec![event])
    };
    let cases = [
        (with_tests("failed", "some"), WorkerStatus::Failed),
        (with_tests("did_not_run", "zero"), WorkerStatus::Unverified),
        (with_tests("passed", "unproven"), WorkerStatus::Unverified),
        (with_tests("passed", "some"), WorkerStatus::Done),
    ];
    for (envelope, status) in cases {
        assert_eq!(
            status_of(Some(&envelope), WorkerFacts::default()).0,
            status,
            "{envelope}"
        );
    }
}

#[test]
fn stop_and_spend_cap_outrank_the_run_s_own_claim() {
    let mut capped = completed(vec![run_event("cargo test", "test", 0, "")]);
    capped["budget_exhausted"] = json!({"max_cost_usd": 0.01});
    assert_eq!(
        status_of(Some(&capped), WorkerFacts::default()),
        (WorkerStatus::Blocked, "spend_cap".to_string())
    );

    let stopped = WorkerFacts {
        stop_requested: true,
        ..WorkerFacts::default()
    };
    assert_eq!(status_of(None, stopped).0, WorkerStatus::Stopped);
}

#[test]
fn only_a_command_printed_pr_url_is_reported() {
    let envelope = completed(vec![
        run_event("cargo test", "test", 0, ""),
        run_event(
            "gh pr create --fill",
            "",
            0,
            "Creating pull request\nhttps://github.com/acme/widgets/pull/42\n",
        ),
    ]);
    let mut prose = envelope.clone();
    prose["assistant_text"] = json!("Opened https://github.com/acme/widgets/pull/99");
    assert_eq!(
        classify(Some(&prose), WorkerFacts::default())
            .pr_url
            .as_deref(),
        Some("https://github.com/acme/widgets/pull/42")
    );
    assert_eq!(
        find_pr_url("see https://github.com/acme/widgets/issues/3"),
        None
    );
}

fn with_required_check(mut envelope: Value, observed: &str, output: &str) -> Value {
    envelope["completion_receipt"] = json!({
        "required_checks": [{
            "name": "python3 -m unittest",
            "observed": observed,
            "reason": "",
            "exit_code": if observed == "passed" { 0 } else { 1 },
            "output": output,
        }],
        "required_checks_verified": observed == "passed",
    });
    envelope
}

/// The measured run's worker envelope: it ran its tests only as variants of
/// the declared check, so nothing matched and every worker read
/// `unverified / no_check_evidence`.
fn run3_worker_envelope() -> Value {
    let mut background = run_event("python3 -m unittest discover -s tests", "", 0, "");
    background["raw_output"]["data"]["run_outcome"]["command_status"] = json!("running");
    completed(vec![
        run_event("python3 -m unittest discover -s tests -t .", "", 0, "Ran 3 tests\nOK"),
        run_event(
            "python3 -m unittest tests.dialects.test_duckdb tests.dialects.test_snowflake 2>&1 | tail -15",
            "",
            0,
            "Ran 3 tests\nOK",
        ),
        background,
        json!({"tool_name": "wait_command", "status": "completed",
               "raw_output": {"text": "Ran 3 tests\nOK"}}),
    ])
}

fn run3_facts() -> WorkerFacts {
    WorkerFacts {
        verify_command: Some("python -m unittest discover -s tests".to_string()),
        // The worker branch holds its commit, so the check alone decides.
        diff: Some(DiffStat {
            files_changed: 1,
            commits: 1,
            ..DiffStat::default()
        }),
        ..WorkerFacts::default()
    }
}

/// The falsifier for the pool's verdict: the same envelope that read
/// `unverified / no_check_evidence` lands done, or failed with the check's
/// output, once the receipt carries the required check the gate ran.
#[test]
fn a_required_check_decides_the_measured_variant_shape() {
    assert_eq!(
        status_of(Some(&run3_worker_envelope()), run3_facts()),
        (WorkerStatus::Unverified, "no_check_evidence".to_string())
    );

    let passed = with_required_check(run3_worker_envelope(), "passed", "Ran 3 tests\nOK");
    let result = classify(Some(&passed), run3_facts());
    assert_eq!(
        (result.status, result.reason.as_str()),
        (WorkerStatus::Done, "checks_passed")
    );
    assert_eq!(result.checks[0].source, "required_check");

    // Three refused stops with no write end the run with the check on its
    // receipt; the long output is cut to its end, where the failure is.
    let long = format!("{}\nAssertionError: 2 != 3", "noise ".repeat(1000));
    let mut ended = run3_worker_envelope();
    ended["end_reason"] = json!("incomplete");
    ended["stop_reason"] = json!("required_checks_failed");
    let failed = with_required_check(ended, "failed", &long);
    let result = classify(Some(&failed), run3_facts());
    assert_eq!(result.status, WorkerStatus::Failed);
    let output = result.checks[0]
        .output
        .as_deref()
        .expect("failed check output");
    assert!(output.ends_with("AssertionError: 2 != 3"), "{output}");
    assert_eq!(output.chars().count(), CHECK_OUTPUT_TAIL_CHARS);
    assert!(!result.checks[0].passed);

    let completed_red =
        with_required_check(run3_worker_envelope(), "failed", "FAILED (failures=1)");
    assert_eq!(
        status_of(Some(&completed_red), run3_facts()),
        (WorkerStatus::Failed, "check_failed".to_string())
    );
}

/// The branch decides what landed, not the worker: a completed, checked run
/// is `done` only when the worker branch holds its commits.
#[test]
fn a_finished_worker_is_done_only_when_its_branch_holds_the_work() {
    let mut envelope = completed(vec![run_event("make check", "test", 0, "ok")]);
    envelope["work_landed"] = json!(true);
    let landed = |diff: Option<DiffStat>, landing: Landing| {
        let result = classify(
            Some(&envelope),
            WorkerFacts {
                diff,
                landing,
                ..WorkerFacts::default()
            },
        );
        (result.status, result.reason)
    };
    let committed = DiffStat {
        files_changed: 2,
        commits: 1,
        ..DiffStat::default()
    };
    assert_eq!(
        landed(Some(committed.clone()), Landing::default()).0,
        WorkerStatus::Done
    );
    // The worker says it landed work; its branch holds none (pair 34).
    assert_eq!(
        landed(Some(DiffStat::default()), Landing::default()),
        (WorkerStatus::Failed, "nothing_landed".to_string())
    );
    // Edits left in the worktree are not on the branch.
    let uncommitted = DiffStat {
        uncommitted: 3,
        ..DiffStat::default()
    };
    assert_eq!(
        landed(Some(uncommitted), Landing::default()),
        (WorkerStatus::Failed, "nothing_landed".to_string())
    );
    assert_eq!(
        landed(
            Some(committed),
            Landing::stranded("abc", "HEAD does not build on the worker branch")
        ),
        (WorkerStatus::Failed, "work_stranded".to_string())
    );
    // A branch the pool could not read is not a clean one.
    assert_eq!(
        landed(None, Landing::default()),
        (WorkerStatus::Unverified, "landing_unmeasured".to_string())
    );
}

/// A worker the pool lowered to make room for another, stopped by Harn at
/// that cap, reads as the shared ceiling's stop; at its own cap, as its own.
#[test]
fn a_spend_stop_names_the_pool_only_when_the_pool_lowered_the_cap() {
    let envelope = json!({"budget_exhausted": {"kind": "llm_cost_usd"}, "end_reason": "budget"});
    let lowered = classify(
        Some(&envelope),
        WorkerFacts {
            pool_limited: true,
            ..WorkerFacts::default()
        },
    );
    assert_eq!(
        (lowered.status, lowered.reason.as_str()),
        (WorkerStatus::Blocked, "pool_budget_exhausted")
    );
    let own = classify(Some(&envelope), WorkerFacts::default());
    assert_eq!(
        (own.status, own.reason.as_str()),
        (WorkerStatus::Blocked, "spend_cap")
    );
}
