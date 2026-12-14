//! Commands the agent started in the background, shown as one live row.
//!
//! A `run` that returns `command_status: running` has not finished: it handed
//! back a handle, and the command's outcome arrives later on whichever call
//! next observes that handle (`wait_command`, `poll_command`, `kill_command`).
//! The transcript used to show the launch as a finished `✓ Ran … (exit -1)`
//! and each observation as a row of its own, so one command read as three
//! events and the waiting showed twice. This module keeps the launch row
//! running, feeds it the command's latest output line, and settles it with the
//! command's real outcome; the observing call's row folds away, because its
//! result is now on the row of the command it observed.

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::PathBuf;

use burin_tui_state::{TimelineStore, ToolStatus};
use serde_json::Value;

/// Route a finished call's result through the session's background commands.
/// Returns `true` when the call's row folded away because its result now shows
/// on the row of the command it observed.
pub(in crate::core) fn settle_finished_call(
    app: &mut super::App,
    tool_call_id: &str,
    raw_output: &Value,
    status: ToolStatus,
    preview: Option<&str>,
) -> bool {
    let Some((row_key, name)) = app
        .timeline
        .tool_call(tool_call_id)
        .map(|entry| (entry.row_key, entry.name.clone()))
    else {
        return false;
    };
    let fate = app.background_commands.observe(
        &mut app.timeline,
        &name,
        row_key,
        raw_output,
        status,
        preview,
    );
    if fate != RowFate::FoldAway {
        return false;
    }
    app.timeline.fold_away_tool_call(tool_call_id);
    app.runtime.set_running_phase(None);
    true
}

/// One command still running in the background.
#[derive(Clone, Debug)]
pub(in crate::core) struct BackgroundCommand {
    /// The launch row, addressed across turns by its stable key.
    row_key: u64,
    /// The file the command's combined output is written to, when known.
    artifact: Option<PathBuf>,
    /// The last output line shown, so an unchanged tail does not re-render.
    last_line: Option<String>,
}

/// Every background command of the session, by the handle Harn returned.
#[derive(Clone, Debug, Default)]
pub(in crate::core) struct BackgroundCommands {
    by_handle: HashMap<String, BackgroundCommand>,
}

/// The typed facts a command result carries about a background handle.
struct HandleOutcome<'a> {
    handle_id: &'a str,
    status: &'a str,
}

fn handle_outcome(raw_output: &Value) -> Option<HandleOutcome<'_>> {
    let outcome = raw_output.get("data")?.get("run_outcome")?;
    let handle_id = outcome.get("handle_id")?.as_str()?.trim();
    let status = outcome.get("command_status")?.as_str()?.trim();
    (!handle_id.is_empty() && !status.is_empty()).then_some(HandleOutcome { handle_id, status })
}

/// The output file named in the model-facing text. Harn does not type this
/// path yet, so it is read from the one sentence that carries it.
fn artifact_path(raw_output: &Value) -> Option<PathBuf> {
    let text = raw_output.get("text")?.as_str()?;
    let after = text.split("Output artifact: ").nth(1)?;
    let path = after
        .split_whitespace()
        .next()?
        .trim_end_matches(['.', ',', ')']);
    (!path.is_empty()).then(|| PathBuf::from(path))
}

fn observes_a_handle(tool_name: &str) -> bool {
    burin_tui_state::observes_a_command(tool_name)
}

/// What the caller should do with the row of the call that just finished.
#[derive(Debug, PartialEq, Eq)]
pub(in crate::core) enum RowFate {
    /// Keep the row as the caller finished it.
    Keep,
    /// The call's result now lives on the background command's row.
    FoldAway,
}

impl BackgroundCommands {
    /// Take in a finished call's result. `row_key` is that call's own row.
    pub(in crate::core) fn observe(
        &mut self,
        timeline: &mut TimelineStore,
        tool_name: &str,
        row_key: u64,
        raw_output: &Value,
        settled_status: ToolStatus,
        settled_preview: Option<&str>,
    ) -> RowFate {
        let Some(outcome) = handle_outcome(raw_output) else {
            return RowFate::Keep;
        };
        if outcome.status == "running" {
            if let Some(command) = self.by_handle.get(outcome.handle_id) {
                // An observation of a command that is still going: its row
                // already says so, so this call's row adds nothing.
                return if observes_a_handle(tool_name) && command.row_key != row_key {
                    RowFate::FoldAway
                } else {
                    RowFate::Keep
                };
            }
            timeline.set_tool_row_state(row_key, ToolStatus::Running, Some(RUNNING.to_string()));
            self.by_handle.insert(
                outcome.handle_id.to_string(),
                BackgroundCommand {
                    row_key,
                    artifact: artifact_path(raw_output),
                    last_line: None,
                },
            );
            return RowFate::Keep;
        }
        let Some(command) = self.by_handle.remove(outcome.handle_id) else {
            return RowFate::Keep;
        };
        // The observer names the command in its own words (a shell-wrapped
        // spelling); the launch row already shows it, so keep the outcome.
        let outcome_only = settled_preview.map(|preview| {
            let first = preview.lines().next().unwrap_or_default();
            first.split(", ").next().unwrap_or(first).to_string()
        });
        timeline.set_tool_row_state(command.row_key, settled_status, outcome_only);
        if observes_a_handle(tool_name) && command.row_key != row_key {
            RowFate::FoldAway
        } else {
            RowFate::Keep
        }
    }

    /// Whether any command is still running, so the frame loop knows to look.
    pub(in crate::core) fn any_running(&self) -> bool {
        !self.by_handle.is_empty()
    }

    /// A tracked command outlives the tool call that launched it.
    pub(in crate::core) fn tracks_row(&self, row_key: u64) -> bool {
        self.by_handle
            .values()
            .any(|command| command.row_key == row_key)
    }

    /// Show each running command's latest output line on its row. Returns
    /// whether any row changed.
    pub(in crate::core) fn refresh_tails(&mut self, timeline: &mut TimelineStore) -> bool {
        let mut changed = false;
        for command in self.by_handle.values_mut() {
            let Some(line) = command.artifact.as_ref().and_then(|path| last_line(path)) else {
                continue;
            };
            if command.last_line.as_deref() == Some(line.as_str()) {
                continue;
            }
            timeline.set_tool_row_state(
                command.row_key,
                ToolStatus::Running,
                Some(format!("{RUNNING}, {line}")),
            );
            command.last_line = Some(line);
            changed = true;
        }
        changed
    }

    /// Forget every command, as when the session's background commands stop.
    pub(in crate::core) fn clear(&mut self) {
        self.by_handle.clear();
    }
}

const RUNNING: &str = "running in background";

/// Bytes read from the end of an output file to find its last line.
const TAIL_BYTES: u64 = 4096;

/// The last non-empty line of `path`, read from its tail only.
fn last_line(path: &std::path::Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(TAIL_BYTES)))
        .ok()?;
    let mut tail = Vec::new();
    file.read_to_end(&mut tail).ok()?;
    let text = String::from_utf8_lossy(&tail);
    text.lines()
        .map(str::trim)
        .rfind(|line| !line.is_empty())
        .map(|line| line.chars().take(120).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn launch(handle: &str, artifact: &str) -> Value {
        json!({
            "text": format!("Command running in background. Handle: {handle}. Output artifact: {artifact}"),
            "data": {"command_status": "running",
                     "run_outcome": {"handle_id": handle, "command_status": "running", "exit_code": -1}},
        })
    }

    fn settled(handle: &str) -> Value {
        json!({
            "text": "Command succeeded (exit 0)\nstep 12",
            "data": {"command_status": "succeeded",
                     "run_outcome": {"handle_id": handle, "command_status": "succeeded", "exit_code": 0}},
        })
    }

    /// The falsifier for "one command read as three events": the launch row
    /// runs, shows the latest line, and settles with the outcome, while the
    /// wait that observed it folds away.
    #[test]
    fn a_background_command_is_one_row_from_launch_to_outcome() {
        let dir = tempfile::tempdir().expect("tempdir");
        let artifact = dir.path().join("combined.txt");
        std::fs::write(&artifact, "step 1\nstep 2\n").expect("artifact");
        let mut timeline = TimelineStore::new();
        let mut commands = BackgroundCommands::default();

        timeline.begin_tool_call("run-1", "run");
        timeline.finish_tool_call("run-1", ToolStatus::Ok, Some("Command running".into()));
        let launch_row = timeline.tool_call("run-1").unwrap().row_key;
        let fate = commands.observe(
            &mut timeline,
            "run",
            launch_row,
            &launch("h-1", &artifact.to_string_lossy()),
            ToolStatus::Ok,
            None,
        );
        assert_eq!(fate, RowFate::Keep);
        let row = timeline.tool_call_by_row_key(launch_row).unwrap();
        assert_eq!(row.status, ToolStatus::Running);
        assert_eq!(row.output_preview.as_deref(), Some(RUNNING));

        assert!(commands.refresh_tails(&mut timeline));
        let row = timeline.tool_call_by_row_key(launch_row).unwrap();
        assert_eq!(
            row.output_preview.as_deref(),
            Some("running in background, step 2")
        );
        assert!(
            !commands.refresh_tails(&mut timeline),
            "an unchanged tail is not news"
        );

        timeline.begin_tool_call("wait-1", "wait_command");
        timeline.finish_tool_call("wait-1", ToolStatus::Ok, None);
        let wait_row = timeline.tool_call("wait-1").unwrap().row_key;
        let fate = commands.observe(
            &mut timeline,
            "wait_command",
            wait_row,
            &settled("h-1"),
            ToolStatus::Ok,
            Some("Exit 0, /bin/zsh -c for i in 1 2\nstep 12"),
        );
        assert_eq!(fate, RowFate::FoldAway);
        let row = timeline.tool_call_by_row_key(launch_row).unwrap();
        assert_eq!(row.status, ToolStatus::Ok);
        assert_eq!(row.output_preview.as_deref(), Some("Exit 0"));
        assert!(!commands.any_running());
    }

    #[test]
    fn a_result_for_an_unknown_handle_leaves_its_row_alone() {
        let mut timeline = TimelineStore::new();
        let mut commands = BackgroundCommands::default();
        timeline.begin_tool_call("wait-1", "wait_command");
        timeline.finish_tool_call("wait-1", ToolStatus::Ok, None);
        let row = timeline.tool_call("wait-1").unwrap().row_key;
        let fate = commands.observe(
            &mut timeline,
            "wait_command",
            row,
            &settled("h-9"),
            ToolStatus::Ok,
            None,
        );
        assert_eq!(fate, RowFate::Keep);
    }
}
