use burin_tui_protocol::{decode_session_restore_tool_call_result, ToolCallRestoreSummary};
use serde_json::Value;

use super::super::review_apply::ReviewRestoreRequest;
use super::App;

impl App {
    pub(super) fn reject_review_restore(&mut self, request: ReviewRestoreRequest, message: &str) {
        self.record_startup_diagnostics([
            burin_tui_util::secret_redaction::redact_secrets_in_text(&format!(
                "File restore for {} in conversation {} failed: {message}",
                request.tool_call_id, request.session_id,
            )),
        ]);
        if self.session_id.as_deref() == Some(request.session_id.as_str()) {
            self.set_ui_notice_sticky(Some(
                burin_tui_util::localization::translate(
                    "Could not restore the reviewed files. Open /doctor for details.",
                )
                .to_string(),
            ));
        }
    }

    pub(super) fn accept_review_restore(&mut self, request: ReviewRestoreRequest, result: &Value) {
        if self.session_id.as_deref() != Some(request.session_id.as_str()) {
            return;
        }
        let summary = match self.present_tool_call_restore(&request.tool_call_id, result) {
            Ok(summary) => summary,
            Err(message) => {
                self.reject_review_restore(request, &message);
                return;
            }
        };
        let restored = summary
            .restored_paths
            .into_iter()
            .filter(|path| {
                request.paths.contains(path)
                    && !summary
                        .skipped_paths_with_reasons
                        .iter()
                        .any(|skipped| &skipped.path == path)
            })
            .collect::<Vec<_>>();
        self.overlay_data
            .review
            .confirm_restored_paths(&request.tool_call_id, &restored);
    }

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
