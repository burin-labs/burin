//! Harn's tool-call lifecycle vocabulary, decoded once.
//!
//! A `tool_call_update` reports its stage as a free string and, on a failure,
//! its cause under `_meta.harn.errorCategory`. Harn owns both vocabularies. This
//! module is the ONE place the stage strings are matched, so every consumer
//! projects the decoded value onto its own shape — the interactive timeline's
//! render status, the stop-explanation evidence tally — instead of keeping its
//! own copy of the strings to drift against (bc#5347).

/// What a command's before-and-after census found it changed in the project.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CommandCensus {
    /// Changed paths, relative to the project root. The list may be cut short.
    pub changed_paths: Vec<String>,
    /// How many more paths changed than `changed_paths` lists.
    pub more: u64,
}

impl CommandCensus {
    /// Whether the command changed any project file.
    #[must_use]
    pub fn changed(&self) -> bool {
        !self.changed_paths.is_empty() || self.more > 0
    }
}

/// Read a `run` or `verify` result's census from `data.workspace_mutation`.
/// `None` means the command declared none, which says nothing about whether it
/// wrote: no census could be taken, or the command has not settled.
#[must_use]
pub fn command_census(raw_output: Option<&serde_json::Value>) -> Option<CommandCensus> {
    let mutation = raw_output?.get("data")?.get("workspace_mutation")?;
    let status = mutation.get("mutation_status")?.as_str()?;
    if !matches!(status, "applied" | "not_applied") {
        return None;
    }
    let changed_paths = mutation
        .get("changed_paths")
        .and_then(serde_json::Value::as_array)
        .map(|paths| {
            paths
                .iter()
                .filter_map(serde_json::Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let more = mutation
        .get("more")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(0);
    Some(CommandCensus {
        changed_paths,
        more,
    })
}

/// The lifecycle stage a `tool_call_update` reports.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolCallLifecycle {
    /// Announced or parsing arguments; not executing yet.
    Pending,
    /// Executing now.
    Running,
    /// Ran and succeeded.
    Completed,
    /// Ran and failed. The update's `errorCategory` names why when Harn
    /// classified it.
    Failed,
    /// Aborted before execution because the call's arguments could not be
    /// parsed, so it never ran.
    ParseAborted,
}

impl ToolCallLifecycle {
    /// Decode a wire `status`. Unrecognized values are [`Self::Pending`]: a
    /// stage we do not know about has not reported an outcome we can act on.
    #[must_use]
    pub fn from_wire(status: &str) -> Self {
        match status {
            "completed" | "success" | "ok" => Self::Completed,
            "failed" | "error" => Self::Failed,
            "parse_aborted" | "aborted" => Self::ParseAborted,
            "in_progress" | "running" => Self::Running,
            _ => Self::Pending,
        }
    }

    /// `true` once the call can no longer change outcome.
    #[must_use]
    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::ParseAborted)
    }
}

/// Whether a call changed the workspace, as Harn reports it under
/// `_meta.harn.mutationStatus`. Harn's `ToolMutationStatus` owns the values.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolMutationStatus {
    /// The call changed the workspace.
    Applied,
    /// The call ran and changed nothing.
    Unchanged,
    /// The call did not run, so it changed nothing.
    NotApplied,
    /// Harn cannot say: the call stopped before it reported a result.
    Unknown,
}

impl ToolMutationStatus {
    /// Decode a wire value. An unrecognized value is [`Self::Unknown`], the
    /// one answer that claims nothing.
    #[must_use]
    pub fn from_wire(status: &str) -> Self {
        match status {
            "applied" => Self::Applied,
            "unchanged" => Self::Unchanged,
            "not_applied" => Self::NotApplied,
            _ => Self::Unknown,
        }
    }
}

/// `true` when Harn's `errorCategory` says the call was cut off by a stop
/// rather than failing on its own: `cancelled` or `abandoned_at_loop_exit`.
/// Such a call reported no outcome. Every other category is a real failure
/// with its own cause, and `None` names no cause either way.
#[must_use]
pub fn error_category_is_stop_cutoff(category: Option<&str>) -> bool {
    matches!(category, Some("cancelled" | "abandoned_at_loop_exit"))
}

/// Harn's schema for the receipt a batched tool call carries in its output.
const TOOL_BATCH_DISPOSITION_SCHEMA: &str = "harn.agent_tool_batch_disposition.v1";

/// `true` when a `tool_call_update`'s output says Harn never dispatched the call.
///
/// Deferred, blocked and resolved proposals have no tool effect. Their typed
/// receipts describe scheduling or control decisions rather than failed actions.
///
/// Reads the typed receipt only. Without a receipt the call is not claimed as
/// undispatched.
#[must_use]
pub fn tool_call_not_dispatched(raw_output: Option<&serde_json::Value>) -> bool {
    let Some(receipt) = raw_output.and_then(|output| output.get("dispatch_receipt")) else {
        return false;
    };
    let schema = receipt.get("schema").and_then(serde_json::Value::as_str);
    let disposition = receipt
        .get("disposition")
        .and_then(serde_json::Value::as_str);
    // Unknown dispositions keep the row. The shared disposition fixture ties
    // all three product readers to Harn's exhaustive enum census.
    schema == Some(TOOL_BATCH_DISPOSITION_SCHEMA)
        && matches!(
            disposition,
            Some("deferred" | "skipped_after_blocking_result" | "resolved")
        )
}

/// The update's output with the producer's typed facts (`_meta.harn.data`)
/// beside its text, as the `{text, data}` pair the live envelope carries.
///
/// A live update's `rawOutput` is the handler envelope with `data` inside. A
/// replayed one is the bare observation text, with the same facts only under
/// `_meta.harn.data`, so a restored failed command read as a success (bc#9208).
/// An output that is already an object keeps its own shape.
pub(crate) fn with_update_data(
    raw_output: Option<serde_json::Value>,
    update: &serde_json::Value,
) -> Option<serde_json::Value> {
    let data = update
        .pointer("/_meta/harn/data")
        .filter(|data| data.is_object());
    match (raw_output, data) {
        (Some(serde_json::Value::String(text)), Some(data)) => {
            Some(serde_json::json!({ "text": text, "data": data }))
        }
        (raw_output, _) => raw_output,
    }
}

/// The update's output with a receipt Harn put on the update itself moved
/// inside it, so [`tool_call_not_dispatched`] reads one location.
///
/// Harn's ACP adapter writes the receipt into `rawOutput`, but a receipt on the
/// update is the same fact and the loop detector already honours both. An
/// output that is not an object keeps its value; the receipt is then dropped
/// rather than the output.
pub(crate) fn with_update_dispatch_receipt(
    raw_output: Option<serde_json::Value>,
    update: &serde_json::Value,
) -> Option<serde_json::Value> {
    let Some(receipt) = update.get("dispatch_receipt") else {
        return raw_output;
    };
    match raw_output {
        None => Some(serde_json::json!({ "dispatch_receipt": receipt })),
        Some(serde_json::Value::Object(mut output)) => {
            output
                .entry("dispatch_receipt")
                .or_insert_with(|| receipt.clone());
            Some(serde_json::Value::Object(output))
        }
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn receipt_output(disposition: &str) -> serde_json::Value {
        json!({
            "message": "[deferred `edit` tool call]\nThis call was NOT executed.",
            "dispatch_receipt": {
                "schema": "harn.agent_tool_batch_disposition.v1",
                "disposition": disposition,
                "reason": "effect_phase_boundary",
                "tool_name": "edit",
                "tool_call_id": "tc_6",
            },
        })
    }

    // Every disposition, in both receipt locations, is covered through the
    // decoder by `engine/tests/tool_batch_dispositions.rs`, against the table
    // the loop detector is tested on too.
    #[test]
    fn prose_alone_is_never_read_as_undispatched() {
        assert!(!tool_call_not_dispatched(None));
        assert!(!tool_call_not_dispatched(Some(
            &json!({"text": "edit failed"})
        )));
        assert!(!tool_call_not_dispatched(Some(
            &json!({"message": "[deferred `edit` tool call]\nThis call was NOT executed."})
        )));
    }

    #[test]
    fn a_top_level_receipt_never_replaces_the_output() {
        let update = json!({"dispatch_receipt": receipt_output("deferred")["dispatch_receipt"]});
        assert_eq!(
            with_update_dispatch_receipt(Some(json!("plain text")), &update),
            Some(json!("plain text"))
        );
        let own = receipt_output("executed");
        assert_eq!(
            with_update_dispatch_receipt(Some(own.clone()), &update),
            Some(own),
            "the output's own receipt wins"
        );
    }

    #[test]
    fn decodes_harn_wire_statuses() {
        for (wire, want) in [
            ("completed", ToolCallLifecycle::Completed),
            ("success", ToolCallLifecycle::Completed),
            ("ok", ToolCallLifecycle::Completed),
            ("failed", ToolCallLifecycle::Failed),
            ("error", ToolCallLifecycle::Failed),
            ("parse_aborted", ToolCallLifecycle::ParseAborted),
            ("aborted", ToolCallLifecycle::ParseAborted),
            ("in_progress", ToolCallLifecycle::Running),
            ("running", ToolCallLifecycle::Running),
            ("pending", ToolCallLifecycle::Pending),
            // A stage we do not know about has reported no outcome to act on.
            ("some_future_stage", ToolCallLifecycle::Pending),
        ] {
            assert_eq!(ToolCallLifecycle::from_wire(wire), want, "wire: {wire}");
        }
    }

    #[test]
    fn only_settled_stages_are_terminal() {
        assert!(ToolCallLifecycle::Completed.is_terminal());
        assert!(ToolCallLifecycle::Failed.is_terminal());
        assert!(ToolCallLifecycle::ParseAborted.is_terminal());
        assert!(!ToolCallLifecycle::Running.is_terminal());
        assert!(!ToolCallLifecycle::Pending.is_terminal());
    }
}
