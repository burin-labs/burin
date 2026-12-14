//! The typed result a finished worker reports, derived from its own
//! `burin headless agent --print-json` envelope.
//!
//! The rule this module exists to hold: **`done` needs evidence.** A worker
//! that says it finished but ran no check, a worker that exited without an
//! envelope, and a worker whose envelope is empty all read as something other
//! than `done`. A coordinator that counted those as finished work would be
//! reading absence as success.

use serde::Serialize;
use serde_json::Value;

/// What a finished worker's work amounts to.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkerStatus {
    /// The run completed and every check it ran last passed.
    Done,
    /// The run cannot go on without someone: its spend cap ran out, or an
    /// approval it needed was refused.
    Blocked,
    /// The run ended without finishing, or a check it ran last failed.
    Failed,
    /// A stop ended it.
    Stopped,
    /// The run says it finished, but nothing it ran proves the work.
    Unverified,
}

impl WorkerStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Done => "done",
            Self::Blocked => "blocked",
            Self::Failed => "failed",
            Self::Stopped => "stopped",
            Self::Unverified => "unverified",
        }
    }
}

/// One check the worker ran, with the exit code it observed.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct CheckRun {
    /// The command line, or the required check's name.
    pub command: String,
    pub exit_code: Option<i64>,
    pub passed: bool,
    /// `required_check` for a host-declared check from the completion receipt,
    /// `run` for a `run` call the agent made with a check intent or the
    /// worker's declared verify command.
    pub source: &'static str,
    /// The end of a required check's output, so the coordinator can see why
    /// it failed. `None` for a `run` call, whose output stays in its envelope.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
}

/// What the worker branch holds over the start commit, plus the edits left
/// uncommitted in the worktree, which no merge of the branch carries.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct DiffStat {
    pub files_changed: u64,
    pub insertions: u64,
    pub deletions: u64,
    pub commits: u64,
    pub uncommitted: u64,
}

/// A worktree HEAD whose commits could not be kept on the worker branch.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Stranded {
    pub head: String,
    pub reason: String,
}

/// Where the pool found the worker's commits at finish.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Landing {
    /// The branch (or, detached, the commit) the worker committed on when it
    /// was not the worker branch; the pool moved the worker branch there.
    pub committed_on: Option<String>,
    pub stranded: Option<Stranded>,
}

impl Landing {
    pub fn stranded(head: &str, reason: &str) -> Self {
        Self {
            committed_on: None,
            stranded: Some(Stranded {
                head: head.to_string(),
                reason: reason.to_string(),
            }),
        }
    }
}

/// The envelope-independent facts the pool measured itself.
#[derive(Clone, Debug, Default)]
pub struct WorkerFacts {
    pub stop_requested: bool,
    pub exit_code: Option<i32>,
    pub wall_ms: u64,
    pub branch: String,
    pub landing: Landing,
    pub diff: Option<DiffStat>,
    pub verify_command: Option<String>,
    /// The pool lowered this worker's cap below the one it started with to
    /// make room for another, so a spend stop is the shared ceiling's.
    pub pool_limited: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct WorkerResult {
    pub status: WorkerStatus,
    pub reason: String,
    pub checks: Vec<CheckRun>,
    pub branch: String,
    /// Set when the worker committed on a branch of its own; `branch` now
    /// holds that work.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub committed_on: Option<String>,
    /// Set when the worker's HEAD could not be kept on `branch`; its commits
    /// are not on the branch, and the result is never `done`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub work_stranded: Option<Stranded>,
    pub pr_url: Option<String>,
    pub diff: Option<DiffStat>,
    /// `None` when the envelope priced nothing; never a guessed zero.
    pub spend_usd: Option<f64>,
    pub wall_ms: u64,
    pub exit_code: Option<i32>,
    /// The worker's own `end_reason`, kept for diagnosis.
    pub end_reason: Option<String>,
}

/// `run` intents that name a project check. The intent is resolved by the
/// project's declared checks, so a command run with one is a check by
/// declaration rather than by guessing at its argv.
const CHECK_INTENTS: [&str; 3] = ["test", "build", "lint"];

/// How much of a required check's output a result carries, from its end.
const CHECK_OUTPUT_TAIL_CHARS: usize = 2000;

/// The last `CHECK_OUTPUT_TAIL_CHARS` characters of `text`, or `None` when it is blank.
fn output_tail(text: &str) -> Option<String> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    let skip = text.chars().count().saturating_sub(CHECK_OUTPUT_TAIL_CHARS);
    Some(text.chars().skip(skip).collect())
}

/// Classify a finished worker from its envelope (`None` when it wrote none or
/// it did not parse) and the facts the pool measured.
pub fn classify(envelope: Option<&Value>, facts: WorkerFacts) -> WorkerResult {
    let envelope = envelope.filter(|value| value.as_object().is_some_and(|map| !map.is_empty()));
    let checks = envelope
        .map(|value| check_runs(value, facts.verify_command.as_deref()))
        .unwrap_or_default();
    let (status, reason) = landed(envelope, &facts, decide(envelope, &facts, &checks));
    WorkerResult {
        status,
        reason,
        pr_url: envelope.and_then(pr_url),
        spend_usd: envelope.and_then(|value| {
            value
                .pointer("/usage/total_cost_usd")
                .or_else(|| value.pointer("/usage/cost_usd"))
                .and_then(Value::as_f64)
        }),
        end_reason: envelope
            .and_then(|value| value.get("end_reason"))
            .and_then(Value::as_str)
            .map(str::to_string),
        checks,
        branch: facts.branch,
        committed_on: facts.landing.committed_on,
        work_stranded: facts.landing.stranded,
        diff: facts.diff,
        wall_ms: facts.wall_ms,
        exit_code: facts.exit_code,
    }
}

/// A worker's own word that it finished never stands for work on its branch:
/// the pool reads the branch. Commits it could not keep there, a branch it
/// could not read, and a branch with nothing on it while the worker says it
/// landed work or left edits behind all read as something other than `done`.
fn landed(
    envelope: Option<&Value>,
    facts: &WorkerFacts,
    (status, reason): (WorkerStatus, String),
) -> (WorkerStatus, String) {
    if !matches!(status, WorkerStatus::Done | WorkerStatus::Unverified) {
        return (status, reason);
    }
    if facts.landing.stranded.is_some() {
        return (WorkerStatus::Failed, "work_stranded".to_string());
    }
    let Some(diff) = &facts.diff else {
        return (WorkerStatus::Unverified, "landing_unmeasured".to_string());
    };
    let claimed = envelope
        .and_then(|value| value.get("work_landed"))
        .and_then(Value::as_bool)
        == Some(true);
    if diff.commits == 0 && (claimed || diff.uncommitted > 0) {
        return (WorkerStatus::Failed, "nothing_landed".to_string());
    }
    (status, reason)
}

fn decide(
    envelope: Option<&Value>,
    facts: &WorkerFacts,
    checks: &[CheckRun],
) -> (WorkerStatus, String) {
    let terminal_kind = envelope
        .and_then(|value| value.pointer("/terminal/kind"))
        .and_then(Value::as_str);
    if facts.stop_requested || terminal_kind == Some("user_cancelled") {
        return (WorkerStatus::Stopped, "stop_requested".to_string());
    }
    let Some(envelope) = envelope else {
        return (WorkerStatus::Failed, "no_result_envelope".to_string());
    };
    if envelope
        .get("budget_exhausted")
        .is_some_and(|value| !value.is_null())
    {
        let reason = if facts.pool_limited {
            "pool_budget_exhausted"
        } else {
            "spend_cap"
        };
        return (WorkerStatus::Blocked, reason.to_string());
    }
    if host_refused_a_call(envelope) {
        return (WorkerStatus::Blocked, "approval_refused".to_string());
    }
    let end_reason = envelope
        .get("end_reason")
        .and_then(Value::as_str)
        .unwrap_or("");
    match end_reason {
        "completed" | "completed_then_cut" => {
            let required_unverified = envelope
                .pointer("/completion_receipt/required_checks_verified")
                .and_then(Value::as_bool)
                == Some(false);
            if required_unverified || checks.iter().any(|check| !check.passed) {
                (WorkerStatus::Failed, "check_failed".to_string())
            } else if checks.is_empty() {
                (WorkerStatus::Unverified, "no_check_evidence".to_string())
            } else {
                (WorkerStatus::Done, "checks_passed".to_string())
            }
        }
        "unverified" => (WorkerStatus::Unverified, "run_unverified".to_string()),
        "" => (WorkerStatus::Failed, "no_end_reason".to_string()),
        other => {
            let stop = envelope
                .get("stop_reason")
                .and_then(Value::as_str)
                .unwrap_or("");
            (
                WorkerStatus::Failed,
                if stop.is_empty() {
                    other.to_string()
                } else {
                    format!("{other}: {stop}")
                },
            )
        }
    }
}

fn completed_tool_outputs(envelope: &Value) -> impl Iterator<Item = &Value> {
    envelope
        .get("tool_call_events")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|event| event.get("raw_output").is_some_and(|out| !out.is_null()))
}

fn host_refused_a_call(envelope: &Value) -> bool {
    completed_tool_outputs(envelope).any(|event| {
        event
            .pointer("/raw_output/denial/gate")
            .and_then(Value::as_str)
            == Some("host_rejected")
    })
}

/// The latest observation per check, in first-seen order. A check that failed
/// and then passed reads as passed; one that passed and then failed does not.
fn check_runs(envelope: &Value, verify_command: Option<&str>) -> Vec<CheckRun> {
    let mut checks: Vec<CheckRun> = Vec::new();
    let mut record = |check: CheckRun| {
        if let Some(existing) = checks
            .iter_mut()
            .find(|seen| seen.command == check.command && seen.source == check.source)
        {
            *existing = check;
        } else {
            checks.push(check);
        }
    };
    for event in completed_tool_outputs(envelope) {
        let Some(outcome) = event.pointer("/raw_output/data/run_outcome") else {
            continue;
        };
        let command = outcome
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let intent = outcome.get("intent").and_then(Value::as_str).unwrap_or("");
        let declared = verify_command.is_some_and(|verify| verify.trim() == command);
        if command.is_empty() || !(declared || CHECK_INTENTS.contains(&intent)) {
            continue;
        }
        let Some(passed) = run_check_verdict(event.pointer("/raw_output/data").unwrap_or(outcome))
        else {
            continue;
        };
        record(CheckRun {
            command: command.to_string(),
            exit_code: outcome.get("exit_code").and_then(Value::as_i64),
            passed,
            source: "run",
            output: None,
        });
    }
    let required = envelope
        .pointer("/completion_receipt/required_checks")
        .and_then(Value::as_array)
        .into_iter()
        .flatten();
    for check in required {
        let observed = check.get("observed").and_then(Value::as_str).unwrap_or("");
        // A check the person switched off, or one with nothing to check, is a
        // decision about the check rather than evidence for or against the work.
        if matches!(observed, "disabled" | "not_applicable") {
            continue;
        }
        record(CheckRun {
            command: check
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("required check")
                .to_string(),
            exit_code: check.get("exit_code").and_then(Value::as_i64),
            passed: observed == "passed",
            source: "required_check",
            output: check
                .get("output")
                .and_then(Value::as_str)
                .and_then(output_tail),
        });
    }
    checks
}

/// Whether one finished check run passed, from its whole typed envelope, or
/// `None` when it proves nothing either way and so is not evidence.
///
/// The same reading as the IDE's `RunVerdict`: a typed test outcome outranks
/// the exit code, so a runner that exits 0 while reporting failed tests
/// failed, and one that ran no test, or cannot prove it ran any, verified
/// nothing.
fn run_check_verdict(data: &Value) -> Option<bool> {
    let field = |pointer: &str| data.pointer(pointer).and_then(Value::as_str);
    if field("/verifier_unavailable").is_some_and(|reason| !reason.is_empty()) {
        return None;
    }
    let test_status = field("/test_outcome/status");
    let execution = field("/test_outcome/execution");
    if test_status == Some("did_not_run") || matches!(execution, Some("zero" | "unproven")) {
        return None;
    }
    if test_status == Some("failed") {
        return Some(false);
    }
    match field("/run_outcome/command_status")? {
        "succeeded" => Some(true),
        "failed" | "timed_out" | "killed" | "spawn_failed" => Some(false),
        _ => None,
    }
}

/// A pull request URL a command printed. Only command output counts: a URL
/// the model wrote in prose is a claim, and `gh pr create` prints the real one.
fn pr_url(envelope: &Value) -> Option<String> {
    completed_tool_outputs(envelope)
        .filter_map(|event| event.pointer("/raw_output/text").and_then(Value::as_str))
        .filter_map(find_pr_url)
        .last()
}

fn find_pr_url(text: &str) -> Option<String> {
    const PREFIX: &str = "https://github.com/";
    let mut found = None;
    let mut rest = text;
    while let Some(start) = rest.find(PREFIX) {
        let candidate = &rest[start..];
        let end = candidate
            .find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')' | '>' | ']'))
            .unwrap_or(candidate.len());
        let url = &candidate[..end];
        let path: Vec<&str> = url[PREFIX.len()..].split('/').collect();
        if path.len() == 4
            && path[2] == "pull"
            && !path[3].is_empty()
            && path[3].chars().all(|c| c.is_ascii_digit())
        {
            found = Some(url.to_string());
        }
        rest = &candidate[end.max(1)..];
    }
    found
}

#[cfg(test)]
#[path = "outcome_tests.rs"]
mod tests;
