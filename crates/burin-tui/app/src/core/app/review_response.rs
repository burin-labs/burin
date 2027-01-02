use burin_tui_protocol::{decode_session_restore_tool_call_result, ToolCallRestoreSummary};
use serde_json::Value;

use super::App;

impl App {
    pub(super) fn present_tool_call_restore(
        &mut self,
        tool_call_id: &str,
        result: &Value,
    ) -> Result<ToolCallRestoreSummary, String> {
        match decode_session_restore_tool_call_result(result) {
            Ok(summary) if summary.tool_call_id == tool_call_id => {
                self.set_ui_notice(Some(format!(
                    "Restored {} path(s) for tool call {}; {} path(s) skipped.",
                    summary.restored_paths.len(),
                    summary.tool_call_id,
                    summary.skipped_paths_with_reasons.len(),
                )));
                Ok(summary)
            }
            Ok(summary) => Err(format!(
                "Restore response identity mismatch: requested {tool_call_id}, received {}.",
                summary.tool_call_id,
            )),
            Err(error) => Err(format!("Could not decode Harn restore result: {error}")),
        }
    }
}
