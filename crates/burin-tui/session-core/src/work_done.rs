//! What a turn changed before it stopped, read from its tool-call events.
//!
//! A turn cut off by a time limit or a policy stop has no final answer, so the
//! only account of its work is what its calls did. Harn's typed mutation status
//! decides whether a call changed the workspace; the paths and the test verdict
//! come from the tool's own result.

use std::collections::HashMap;

use burin_tui_protocol::{
    command_census, tool_call_dedup_key, CommandCensus, ToolCallLifecycle, ToolMutationStatus,
};
use burin_tui_util::localization::translate;
use serde_json::Value;

use crate::ToolCallEvent;

const TOOL_RUN_OUTCOME_SCHEMA: &str = "burin.tool_run_outcome.v1";
pub(crate) const ABANDONED_AT_LOOP_EXIT: &str = "abandoned_at_loop_exit";

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WorkDone {
    /// Files changed by calls Harn reported as applied and by commands whose
    /// census found changes, first change first.
    pub changed_paths: Vec<String>,
    /// Applied calls whose result named no path.
    pub unnamed_changes: usize,
    /// The verdict of the last test run that finished after the last change,
    /// `None` when no test ran since then or its output proved nothing.
    pub last_test_passed: Option<bool>,
    /// Calls still in flight when the loop stopped; any of them may have
    /// changed the workspace without reporting it.
    pub abandoned_calls: usize,
    /// Calls whose terminal event carries no mutation verdict or an `Unknown`
    /// one (includes the abandoned calls); any of them may have written.
    pub unverified_calls: usize,
}

impl WorkDone {
    pub fn from_tool_call_events(events: &[ToolCallEvent]) -> Self {
        let mut terminal: Vec<&ToolCallEvent> = Vec::new();
        let mut index_by_call: HashMap<&str, usize> = HashMap::new();
        for event in events {
            if !ToolCallLifecycle::from_wire(&event.status).is_terminal() {
                continue;
            }
            let key = tool_call_dedup_key(&event.tool_call_id);
            match index_by_call.get(key) {
                Some(&index) => terminal[index] = event,
                None => {
                    index_by_call.insert(key, terminal.len());
                    terminal.push(event);
                }
            }
        }
        let mut work = Self::default();
        for event in terminal {
            if event.error_category.as_deref() == Some(ABANDONED_AT_LOOP_EXIT) {
                work.abandoned_calls += 1;
            }
            let census = command_census(event.raw_output.as_ref());
            if census.is_none()
                && matches!(
                    event.mutation_status,
                    None | Some(ToolMutationStatus::Unknown)
                )
            {
                work.unverified_calls += 1;
            }
            if let Some(census) = census.filter(CommandCensus::changed) {
                if census.more > 0 {
                    work.unnamed_changes += usize::try_from(census.more).unwrap_or(usize::MAX);
                }
                for path in census.changed_paths {
                    if !work.changed_paths.contains(&path) {
                        work.changed_paths.push(path);
                    }
                }
                work.last_test_passed = None;
            }
            if event.mutation_status == Some(ToolMutationStatus::Applied) {
                let paths = changed_paths(event.raw_output.as_ref());
                if paths.is_empty() {
                    work.unnamed_changes += 1;
                }
                for path in paths {
                    if !work.changed_paths.contains(&path) {
                        work.changed_paths.push(path);
                    }
                }
                work.last_test_passed = None;
            }
            if let Some(attempt) = test_verdict(event.raw_output.as_ref()) {
                work.last_test_passed = match attempt {
                    TestAttempt::Unmeasured => None,
                    TestAttempt::Passed => Some(true),
                    TestAttempt::Failed => Some(false),
                };
            }
        }
        work
    }

    pub fn landed(&self) -> bool {
        !self.changed_paths.is_empty() || self.unnamed_changes > 0
    }

    /// Whether the workspace changed: `None` when nothing reported a change
    /// but a call with no mutation verdict might have made one.
    pub fn measured_landed(&self) -> Option<bool> {
        (self.landed() || self.unverified_calls == 0).then(|| self.landed())
    }

    /// One plain sentence for an operator, or `None` when nothing changed.
    pub fn sentence(&self) -> Option<String> {
        let in_flight = if self.abandoned_calls > 0 {
            translate(" A tool call was still running when it stopped, so the workspace may hold changes it never reported.")
        } else {
            ""
        };
        if !self.landed() {
            return (!in_flight.is_empty()).then(|| in_flight.trim_start().to_string());
        }
        let mut message = match self.changed_paths.as_slice() {
            [] => translate("Before stopping, the agent changed the workspace.").to_string(),
            paths if paths.len() <= 5 => burin_tui_util::localized_format!(
                "Before stopping, the agent changed {paths}.",
                paths = paths.join(", "),
            ),
            paths => burin_tui_util::localized_format!(
                "Before stopping, the agent changed {count} files, including {paths}.",
                count = paths.len(),
                paths = paths[..5].join(", "),
            ),
        };
        let test = match self.last_test_passed {
            Some(true) => translate(" The last test run passed."),
            Some(false) => translate(" The last test run failed."),
            None => "",
        };
        message.push_str(test);
        message.push_str(in_flight);
        Some(message)
    }
}

fn result_data(raw_output: Option<&Value>) -> Option<&Value> {
    raw_output?.get("data")
}

fn changed_paths(raw_output: Option<&Value>) -> Vec<String> {
    result_data(raw_output)
        .and_then(|data| data.get("changed_paths"))
        .and_then(Value::as_array)
        .map(|paths| {
            paths
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

enum TestAttempt {
    Unmeasured,
    Passed,
    Failed,
}

/// A test attempt clears an earlier verdict if its result is unmeasured.
fn test_verdict(raw_output: Option<&Value>) -> Option<TestAttempt> {
    let data = result_data(raw_output)?;
    let outcome = data.get("run_outcome")?;
    if outcome.get("schema").and_then(Value::as_str) != Some(TOOL_RUN_OUTCOME_SCHEMA)
        || outcome.get("intent").and_then(Value::as_str) != Some("test")
    {
        return None;
    }
    let tests = data.get("test_outcome");
    let field = |name: &str| tests.and_then(|t| t.get(name));
    let count = |name: &str| field(name).and_then(Value::as_u64).unwrap_or(0);
    let status = outcome.get("command_status").and_then(Value::as_str);
    if !matches!(status, Some("succeeded" | "failed")) {
        return Some(TestAttempt::Unmeasured);
    }
    let executed = field("execution").and_then(Value::as_str) == Some("executed");
    let measured = match field("status").and_then(Value::as_str) {
        Some("failed") if executed && (count("failed") > 0 || count("errors") > 0) => {
            TestAttempt::Failed
        }
        Some("passed")
            if executed && count("passed") > 0 && count("failed") == 0 && count("errors") == 0 =>
        {
            TestAttempt::Passed
        }
        _ => TestAttempt::Unmeasured,
    };
    Some(measured)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn event(id: &str, mutation: Option<ToolMutationStatus>, data: Value) -> ToolCallEvent {
        ToolCallEvent {
            tool_call_id: id.to_string(),
            tool_name: "tool".to_string(),
            status: "completed".to_string(),
            event: "tool_call_update".to_string(),
            assistant_message_index: 0,
            raw_input: None,
            raw_output: Some(json!({ "data": data })),
            error_category: None,
            mutation_status: mutation,
        }
    }

    fn test_run(id: &str, status: &str, passed: u64) -> ToolCallEvent {
        let test_status = if status == "succeeded" {
            "passed"
        } else {
            "failed"
        };
        event(
            id,
            Some(ToolMutationStatus::Unknown),
            json!({
                "run_outcome": {"schema": TOOL_RUN_OUTCOME_SCHEMA, "intent": "test", "command_status": status},
                "test_outcome": {"execution": "executed", "status": test_status, "passed": passed, "failed": if status == "failed" { 1 } else { 0 }, "errors": 0},
            }),
        )
    }

    #[test]
    fn a_command_census_is_a_measured_change_though_the_call_reports_unknown() {
        let unknown = Some(ToolMutationStatus::Unknown);
        let work = WorkDone::from_tool_call_events(&[
            event(
                "read",
                unknown,
                json!({"workspace_mutation": {"mutation_status": "not_applied", "changed_paths": []}}),
            ),
            event(
                "rewrite",
                unknown,
                json!({"workspace_mutation": {"mutation_status": "applied", "changed_paths": ["a.py", "b.py"], "more": 3}}),
            ),
        ]);
        assert_eq!(work.changed_paths, ["a.py", "b.py"]);
        assert_eq!(work.unnamed_changes, 3);
        assert_eq!(work.unverified_calls, 0);
        assert_eq!(work.measured_landed(), Some(true));
    }

    #[test]
    fn reports_applied_paths_and_only_a_test_run_after_the_last_change() {
        let applied = Some(ToolMutationStatus::Applied);
        let events = vec![
            event("a", applied, json!({"changed_paths": ["src/stock.py"]})),
            test_run("b", "succeeded", 3),
            event(
                "c",
                applied,
                json!({"changed_paths": ["tests/test_stock.py"]}),
            ),
            event(
                "d",
                Some(ToolMutationStatus::NotApplied),
                json!({"changed_paths": ["x.py"]}),
            ),
        ];
        let work = WorkDone::from_tool_call_events(&events);
        assert_eq!(work.changed_paths, ["src/stock.py", "tests/test_stock.py"]);
        assert_eq!(
            work.last_test_passed, None,
            "the pass predates the last change"
        );
        assert_eq!(
            work.sentence().as_deref(),
            Some("Before stopping, the agent changed src/stock.py, tests/test_stock.py.")
        );

        let mut events = events;
        events.push(test_run("e", "succeeded", 0));
        let work = WorkDone::from_tool_call_events(&events);
        assert_eq!(
            work.last_test_passed, None,
            "exit 0 with zero tests run proves nothing"
        );

        events.push(test_run("f", "failed", 0));
        let work = WorkDone::from_tool_call_events(&events);
        assert_eq!(work.last_test_passed, Some(false));
        assert!(work
            .sentence()
            .unwrap()
            .ends_with("The last test run failed."));
    }

    #[test]
    fn a_turn_that_changed_nothing_says_nothing_unless_a_call_was_cut_off() {
        let mut events = vec![
            event("a", Some(ToolMutationStatus::Unchanged), json!({})),
            event("b", Some(ToolMutationStatus::NotApplied), json!({})),
        ];
        let work = WorkDone::from_tool_call_events(&events);
        assert_eq!(work.measured_landed(), Some(false));
        assert_eq!(work.sentence(), None);

        // A finished call with no verdict, or an Unknown one, may have written.
        let mut unjudged = event("u", None, json!({}));
        let work = WorkDone::from_tool_call_events(&[events[0].clone(), unjudged.clone()]);
        assert_eq!(work.measured_landed(), None);
        assert_eq!(work.sentence(), None, "no call was cut off");
        unjudged.mutation_status = Some(ToolMutationStatus::Unknown);
        let work = WorkDone::from_tool_call_events(&[unjudged]);
        assert_eq!(work.measured_landed(), None);

        let mut cut_off = event("c", Some(ToolMutationStatus::Unknown), json!({}));
        cut_off.status = "failed".to_string();
        cut_off.error_category = Some(ABANDONED_AT_LOOP_EXIT.to_string());
        events.push(cut_off);
        let work = WorkDone::from_tool_call_events(&events);
        assert_eq!(work.measured_landed(), None);
        assert!(work.sentence().unwrap().contains("still running"));
    }
}
