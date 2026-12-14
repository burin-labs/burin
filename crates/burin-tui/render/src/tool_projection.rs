//! Boundary projection from state-side tool calls to render-side tool views.

use burin_tui_state::ToolCallEntry;

use crate::tool_call::{action_label, ToolCallView, ToolResultSpoolView, ToolStatus};

/// Project a state-side [`ToolCallEntry`] onto the render-side [`ToolCallView`].
/// The two `ToolStatus` enums live in different crates by design; this is the
/// single mapping site. `ParseAborted` entries are normally removed by state.
pub(super) fn tool_view(entry: &ToolCallEntry) -> ToolCallView {
    let status = match entry.status {
        burin_tui_state::ToolStatus::Pending | burin_tui_state::ToolStatus::Running
            if entry.approval_wait_started_at.is_some() =>
        {
            ToolStatus::AwaitingApproval
        }
        burin_tui_state::ToolStatus::Pending => ToolStatus::Pending,
        burin_tui_state::ToolStatus::Running => ToolStatus::Running,
        burin_tui_state::ToolStatus::Ok => ToolStatus::Ok,
        burin_tui_state::ToolStatus::Error | burin_tui_state::ToolStatus::ParseAborted => {
            ToolStatus::Error
        }
        burin_tui_state::ToolStatus::Interrupted => ToolStatus::Interrupted,
    };
    let evicted_summary = (entry.output_preview_evicted || entry.detail_preview_evicted)
        .then(|| "result evicted from resident cache".to_string());
    let action = action_label(&entry.name, status);
    let output_repeats_action = matches!(action.as_str(), "Edited" | "Wrote")
        && entry.output_preview.as_deref().is_some_and(|output| {
            let normalized = output.trim().trim_end_matches(['.', '!', ':']);
            normalized.eq_ignore_ascii_case(&action)
        });
    let summary = if output_repeats_action {
        // Generic `Edited`/`Wrote` results add nothing beside the action label.
        // Keep the path-bearing input visible in the compact transcript while
        // retaining the raw output for expanded views.
        entry
            .input_preview
            .clone()
            .or_else(|| entry.output_preview.clone())
    } else {
        entry
            .output_preview
            .clone()
            .or(evicted_summary)
            .or_else(|| entry.input_preview.clone())
    };
    ToolCallView {
        name: entry.name.clone(),
        status,
        summary,
        input_preview: entry.input_preview.clone(),
        purpose: entry.purpose.clone(),
        output_preview: entry.output_preview.clone(),
        output_line_count: entry.output_line_count,
        detail_preview: entry.detail_preview.clone(),
        output_spool: entry
            .output_spool
            .as_ref()
            .map(|spool| ToolResultSpoolView {
                path: spool.path.clone(),
                byte_len: spool.byte_len,
                line_count: spool.line_count,
            }),
        expanded: entry.expanded,
        peeked: entry.peeked,
        duration: status
            .is_terminal_display()
            .then(|| entry.duration())
            .flatten(),
        authorization: entry.authorization,
    }
}
