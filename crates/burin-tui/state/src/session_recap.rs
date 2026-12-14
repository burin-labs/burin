//! Presentation projection for Harn's typed durable session recap.
//!
//! Harn owns grouping, completeness, source identity, and replay semantics.
//! This module only maps those facts into Burin's transcript rows.

use burin_tui_protocol::{
    HarnAgentTerminalKind, HarnSessionPromptTurnRecap, HarnSessionRecapCompletionState,
    HarnSessionRecapIteration, HarnSessionRecapPlanFact, HarnSessionRecapPlanStepStatus,
    HarnSessionRecapProgressFact, HarnSessionRecapProgressStatus, HarnSessionRecapSnapshot,
    HarnSessionRecapToolExchange, HarnSessionRecapToolState,
};

use crate::{MessageRole, TimelineStore, ToolStatus};

#[derive(Clone, Debug, Default)]
pub struct SessionRecapToolPresentation {
    pub input_preview: Option<String>,
    pub purpose: Option<String>,
    pub output_preview: Option<String>,
    pub output_line_count: Option<usize>,
    pub detail_preview: Option<String>,
    pub reports_failure: bool,
}

pub type SessionRecapToolPresenter =
    fn(&HarnSessionRecapToolExchange) -> SessionRecapToolPresentation;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SessionRecapProjectionStats {
    pub turns: usize,
    pub messages: usize,
    pub tools: usize,
    pub notices: usize,
    /// Each restored prompt's timeline id, durable row, and caller identity.
    pub prompt_rows: Vec<(String, u64, Option<String>)>,
}

impl TimelineStore {
    /// Replace restored scrollback with one Harn-owned recap projection.
    pub fn replace_from_session_recap(
        &mut self,
        snapshot: &HarnSessionRecapSnapshot,
        present_tool: SessionRecapToolPresenter,
    ) -> SessionRecapProjectionStats {
        self.clear();
        let mut stats = SessionRecapProjectionStats::default();
        for turn in &snapshot.turns {
            stats.turns += 1;
            self.project_recap_turn(turn, &mut stats, present_tool);
        }
        if snapshot.coverage.pending > 0
            || snapshot.coverage.unassigned > 0
            || snapshot.coverage.truncated
        {
            self.push_notice(format!(
                "Saved history is incomplete. Unfinished items: {}. Items without a matching turn: {}{}.",
                snapshot.coverage.pending,
                snapshot.coverage.unassigned,
                if snapshot.coverage.truncated {
                    "; older history omitted"
                } else {
                    ""
                }
            ));
            stats.notices += 1;
        }
        self.discard_tool_timings();
        stats
    }

    fn project_recap_turn(
        &mut self,
        turn: &HarnSessionPromptTurnRecap,
        stats: &mut SessionRecapProjectionStats,
        present_tool: SessionRecapToolPresenter,
    ) {
        self.begin_turn();
        for prompt in &turn.prompts {
            let message_id = self.append_message(MessageRole::User, prompt.text.clone());
            stats.prompt_rows.push((
                message_id,
                prompt.source_event_id,
                prompt.message_id.clone(),
            ));
            stats.messages += 1;
        }
        for iteration in &turn.iterations {
            self.project_recap_iteration(iteration, stats, present_tool);
        }
        if let Some(terminal) = &turn.terminal {
            match terminal
                .kind
                .as_deref()
                .map(HarnAgentTerminalKind::from_wire)
            {
                Some(HarnAgentTerminalKind::UserCancelled) => {
                    self.push_coded_notice("Turn cancelled.", crate::BURIN_TURN_CANCELLED_CODE)
                }
                Some(HarnAgentTerminalKind::Natural) => self.push_notice("Turn finished."),
                Some(HarnAgentTerminalKind::Suspended) => self.push_notice("Turn paused."),
                Some(_) => self.push_error_notice(
                    "Turn stopped before finishing. Use /session inspect for details.",
                ),
                None => self.push_notice("Turn ended."),
            }
            stats.notices += 1;
        } else if turn.state != HarnSessionRecapCompletionState::Complete {
            self.push_notice("This turn has no recorded ending.");
            stats.notices += 1;
        }
    }

    fn project_recap_iteration(
        &mut self,
        iteration: &HarnSessionRecapIteration,
        stats: &mut SessionRecapProjectionStats,
        present_tool: SessionRecapToolPresenter,
    ) {
        enum Fact<'a> {
            Text(&'a str),
            Tool(&'a HarnSessionRecapToolExchange),
            Plan(&'a HarnSessionRecapPlanFact),
            Progress(&'a HarnSessionRecapProgressFact),
        }
        let mut facts = Vec::new();
        facts.extend(
            iteration
                .assistant_text
                .iter()
                .map(|fact| (fact.source_event_id, Fact::Text(fact.text.as_str()))),
        );
        facts.extend(iteration.tools.iter().map(|tool| {
            (
                tool.source_event_ids.first().copied().unwrap_or(u64::MAX),
                Fact::Tool(tool),
            )
        }));
        facts.extend(
            iteration
                .plans
                .iter()
                .map(|plan| (plan.source_event_id, Fact::Plan(plan))),
        );
        facts.extend(
            iteration
                .progress
                .iter()
                .map(|progress| (progress.source_event_id, Fact::Progress(progress))),
        );
        facts.sort_by_key(|(event_id, _)| *event_id);

        for (_, fact) in facts {
            match fact {
                Fact::Text(text) => {
                    self.append_message(MessageRole::Assistant, text.to_string());
                    stats.messages += 1;
                }
                Fact::Tool(tool) => {
                    self.project_recap_tool(tool, present_tool(tool));
                    stats.tools += 1;
                }
                Fact::Plan(plan) => {
                    self.push_notice(plan_notice(plan));
                    stats.notices += 1;
                }
                Fact::Progress(progress) => {
                    self.push_notice(progress_notice(progress));
                    stats.notices += 1;
                }
            }
        }
    }

    fn project_recap_tool(
        &mut self,
        tool: &HarnSessionRecapToolExchange,
        presentation: SessionRecapToolPresentation,
    ) {
        let name = tool.tool_name.as_deref().unwrap_or("tool");
        self.begin_tool_call(&tool.tool_call_id, name);
        if let Some(lines) = presentation.output_line_count {
            self.set_tool_output_line_count(&tool.tool_call_id, lines);
        }
        if let Some(input) = presentation.input_preview {
            self.set_tool_input_preview(&tool.tool_call_id, input);
        }
        if let Some(purpose) = presentation.purpose {
            self.set_tool_purpose(&tool.tool_call_id, purpose);
        }
        if let Some(detail) = presentation.detail_preview {
            self.set_tool_detail_preview(&tool.tool_call_id, detail);
        }
        let mut output = presentation.output_preview;
        if let Some(verification) = &tool.verification {
            let suffix = format!(
                "Verification passed: {}",
                verification.verified_paths.join(", ")
            );
            output = Some(match output {
                Some(output) => format!("{output}\n{suffix}"),
                None => suffix,
            });
        }
        if tool.state == HarnSessionRecapToolState::Incomplete {
            let missing = match (tool.call_observed, tool.result_observed) {
                (false, false) => "call and result were not observed",
                (false, true) => "call was not observed",
                (true, false) => "result was not observed",
                (true, true) => "tool exchange did not reach a terminal event",
            };
            output = Some(match output {
                Some(output) => format!("{output}\nIncomplete: {missing}."),
                None => format!("Incomplete: {missing}."),
            });
        }
        let status = match tool.state {
            HarnSessionRecapToolState::Open => ToolStatus::Running,
            HarnSessionRecapToolState::Completed => ToolStatus::Ok,
            HarnSessionRecapToolState::Failed | HarnSessionRecapToolState::Incomplete => {
                ToolStatus::Error
            }
        };
        let status = if status == ToolStatus::Ok && presentation.reports_failure {
            ToolStatus::Error
        } else {
            status
        };
        if status.is_terminal() {
            self.finish_tool_call(&tool.tool_call_id, status, output);
        } else {
            self.update_tool_status(&tool.tool_call_id, status);
            if let Some(output) = output {
                self.set_tool_output_preview(&tool.tool_call_id, output);
            }
        }
    }
}

fn plan_notice(plan: &HarnSessionRecapPlanFact) -> String {
    let steps = plan
        .steps
        .iter()
        .map(|step| format!("{}: {}", plan_status_label(step.status), step.content))
        .collect::<Vec<_>>()
        .join("; ");
    format!("Plan: {}. {} [{}]", plan.title, plan.summary, steps)
}

fn progress_notice(progress: &HarnSessionRecapProgressFact) -> String {
    let entries = progress
        .entries
        .iter()
        .map(|entry| format!("{}: {}", progress_status_label(entry.status), entry.content))
        .collect::<Vec<_>>()
        .join("; ");
    match progress.message.as_deref() {
        Some(message) if !entries.is_empty() => format!("Progress: {message} [{entries}]"),
        Some(message) => format!("Progress: {message}"),
        None => format!("Progress: {entries}"),
    }
}

fn plan_status_label(status: HarnSessionRecapPlanStepStatus) -> &'static str {
    match status {
        HarnSessionRecapPlanStepStatus::Pending => "pending",
        HarnSessionRecapPlanStepStatus::InProgress => "in progress",
        HarnSessionRecapPlanStepStatus::Completed => "completed",
        HarnSessionRecapPlanStepStatus::Blocked => "blocked",
        HarnSessionRecapPlanStepStatus::Cancelled => "cancelled",
    }
}

fn progress_status_label(status: HarnSessionRecapProgressStatus) -> &'static str {
    match status {
        HarnSessionRecapProgressStatus::Pending => "pending",
        HarnSessionRecapProgressStatus::InProgress => "in progress",
        HarnSessionRecapProgressStatus::Completed => "completed",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_protocol::{
        HarnSessionRecapCoverage, HarnSessionRecapCursor, HarnSessionRecapQuery,
        HarnSessionRecapSource, HarnSessionRecapTextFact,
    };
    use serde_json::json;
    use std::collections::BTreeMap;

    fn test_tool_presentation(tool: &HarnSessionRecapToolExchange) -> SessionRecapToolPresentation {
        SessionRecapToolPresentation {
            input_preview: tool.input.as_ref().map(|_| "provided input".into()),
            purpose: None,
            output_preview: tool.output.as_ref().map(|_| "provided output".into()),
            output_line_count: None,
            detail_preview: None,
            reports_failure: false,
        }
    }

    #[test]
    fn projects_typed_facts_and_explicit_incompleteness() {
        let snapshot = HarnSessionRecapSnapshot {
            schema_version: 1,
            session_id: "s1".into(),
            query: HarnSessionRecapQuery {
                session_id: "s1".into(),
                run_id: None,
                turn_id: None,
                from_event_id: None,
                limit: None,
            },
            cursor: HarnSessionRecapCursor {
                last_event_id: Some(9),
                next_event_id: None,
            },
            coverage: HarnSessionRecapCoverage {
                scanned: 9,
                matched: 8,
                pending: 1,
                unassigned: 0,
                truncated: false,
            },
            source: HarnSessionRecapSource {
                first_event_id: Some(1),
                last_event_id: Some(9),
                events: Vec::new(),
            },
            content_hash: "sha256:content".into(),
            projection_hash: "sha256:projection".into(),
            turns: vec![HarnSessionPromptTurnRecap {
                turn_id: "turn-1".into(),
                run_id: "run-1".into(),
                state: HarnSessionRecapCompletionState::Incomplete,
                prompts: vec![HarnSessionRecapTextFact {
                    text: "Do the work".into(),
                    source_event_id: 1,
                    message_id: Some("prompt-1".into()),
                }],
                iterations: vec![HarnSessionRecapIteration {
                    iteration: Some(1),
                    state: HarnSessionRecapCompletionState::Incomplete,
                    assistant_text: vec![HarnSessionRecapTextFact {
                        text: "Working".into(),
                        source_event_id: 2,
                        message_id: None,
                    }],
                    tools: Vec::new(),
                    plans: Vec::new(),
                    progress: Vec::new(),
                    source_event_ids: vec![2],
                }],
                terminal: None,
                source_event_ids: vec![1, 2],
            }],
            extensions: BTreeMap::new(),
        };
        let mut timeline = TimelineStore::new();
        let stats = timeline.replace_from_session_recap(&snapshot, test_tool_presentation);
        assert_eq!(stats.turns, 1);
        assert_eq!(stats.messages, 2);
        assert_eq!(stats.notices, 2);
        assert_eq!(stats.prompt_rows.len(), 1);
        assert_eq!(stats.prompt_rows[0].1, 1);
        assert_eq!(stats.prompt_rows[0].2.as_deref(), Some("prompt-1"));
        let rendered = timeline
            .items()
            .iter()
            .map(|item| format!("{:?}", item.kind))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(rendered.contains("Do the work"));
        assert!(!rendered.contains("Iteration"));
        assert!(rendered.contains("no recorded ending"));
        assert!(rendered.contains("Unfinished items: 1"));
    }

    #[test]
    fn projects_tools_plans_progress_verification_and_terminal_facts() {
        let snapshot: HarnSessionRecapSnapshot = serde_json::from_value(json!({
            "schemaVersion": 1,
            "sessionId": "s1",
            "query": {
                "sessionId": "s1",
                "runId": null,
                "turnId": null,
                "fromEventId": null,
                "limit": null
            },
            "cursor": { "lastEventId": 8, "nextEventId": null },
            "coverage": {
                "scanned": 8,
                "matched": 8,
                "pending": 0,
                "unassigned": 0,
                "truncated": false
            },
            "source": { "firstEventId": 1, "lastEventId": 8, "events": [] },
            "contentHash": "sha256:content",
            "projectionHash": "sha256:projection",
            "turns": [{
                "turnId": "turn-1",
                "runId": "run-1",
                "state": "complete",
                "prompts": [{ "text": "Fix it", "sourceEventId": 1 }],
                "iterations": [{
                    "iteration": 1,
                    "state": "complete",
                    "assistantText": [{ "text": "Checking", "sourceEventId": 2 }],
                    "tools": [{
                        "toolCallId": "tool-1",
                        "toolName": "test",
                        "state": "completed",
                        "callObserved": true,
                        "resultObserved": true,
                        "input": { "path": "src" },
                        "output": { "passed": true },
                        "verification": {
                            "schema": "harn.dev/verification/v1",
                            "status": "passed",
                            "verifiedPaths": ["src"],
                            "sourceEventId": 4
                        },
                        "sourceEventIds": [3, 4]
                    }],
                    "plans": [{
                        "documentId": "plan-1",
                        "revisionId": "rev-1",
                        "title": "Repair",
                        "summary": "Verify the fix",
                        "steps": [{
                            "id": "step-1",
                            "content": "Run tests",
                            "status": "completed"
                        }],
                        "event": null,
                        "sourceEventId": 5
                    }],
                    "progress": [{
                        "message": "Done",
                        "entries": [{
                            "content": "Tests passed",
                            "status": "completed",
                            "priority": "high"
                        }],
                        "replace": false,
                        "sourceEventId": 6
                    }],
                    "sourceEventIds": [2, 3, 4, 5, 6]
                }],
                "terminal": {
                    "state": "complete",
                    "finalStatus": "completed",
                    "stopReason": "end_turn",
                    "kind": "natural",
                    "owner": "agent",
                    "reason": null,
                    "sourceEventId": 8
                },
                "sourceEventIds": [1, 2, 3, 4, 5, 6, 8]
            }],
            "extensions": {}
        }))
        .expect("typed recap fixture");

        let mut timeline = TimelineStore::new();
        let stats = timeline.replace_from_session_recap(&snapshot, test_tool_presentation);
        assert_eq!(stats.messages, 2);
        assert_eq!(stats.tools, 1);
        assert_eq!(stats.notices, 3);
        let tool = timeline.tool_calls().next().expect("tool row");
        assert_eq!(tool.status, ToolStatus::Ok);
        assert_eq!(tool.input_preview.as_deref(), Some("provided input"));
        assert_eq!(tool.duration(), None, "the recap has no timing endpoints");
        assert!(tool
            .output_preview
            .as_deref()
            .is_some_and(|text| text.contains("Verification passed: src")));
        let rendered = timeline
            .items()
            .iter()
            .map(|item| format!("{:?}", item.kind))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(rendered.contains("Plan: Repair"));
        assert!(rendered.contains("completed: Run tests"));
        assert!(rendered.contains("Progress: Done"));
        assert!(rendered.contains("completed: Tests passed"));
        assert!(rendered.contains("Turn finished."));
        assert!(!rendered.contains("Turn cancelled."));
        assert!(!rendered.contains("kind: natural"));

        let mut cancelled = snapshot;
        cancelled.turns[0].terminal.as_mut().unwrap().kind = Some("user_cancelled".into());
        timeline.replace_from_session_recap(&cancelled, test_tool_presentation);
        let notice = timeline
            .items()
            .iter()
            .find_map(|item| match &item.kind {
                crate::TimelineKind::Notice(notice) if notice.text == "Turn cancelled." => {
                    Some(notice)
                }
                _ => None,
            })
            .expect("cancelled turn is explicit after restore");
        assert_eq!(
            notice.code.as_deref(),
            Some(crate::BURIN_TURN_CANCELLED_CODE)
        );
        assert!(crate::notice_visible_at(
            notice,
            crate::TranscriptDensity::Minimal
        ));
    }
}
