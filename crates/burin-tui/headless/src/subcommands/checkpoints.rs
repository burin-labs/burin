//! JSON projection of the TUI's checkpoint owner, with a preview-bound restore.

use anyhow::{anyhow, bail, Result};
use burin_tui_util::git_checkpoint;
use burin_tui_util::mutation_receipt::{record_mutation, ArtifactPlan, MutationIntent};
use burin_tui_util::workspace_authority::WorkspaceAuthority;
use serde_json::{json, Value};

use crate::cli_checkpoints::{CheckpointAction, CheckpointArgs};

pub fn run_checkpoint(
    project_root: &str,
    args: &CheckpointArgs,
    authority: WorkspaceAuthority,
) -> Result<Value> {
    // Even read-only listing executes Git. A data-only workspace must not
    // execute workspace commands through this surface.
    if authority.is_data_only() {
        bail!("Git checkpoints are unavailable when the workspace is data only");
    }
    match &args.action {
        CheckpointAction::Create => record_mutation(
            project_root,
            intent("create", "working-tree"),
            ArtifactPlan::Deferred,
            |artifacts| {
                let checkpoint = git_checkpoint::create_checkpoint(project_root, "headless-manual")
                    .map_err(|error| anyhow!(error))?;
                artifacts.push(checkpoint.metadata_path.clone());
                Ok(
                    json!({"status": "created", "checkpoint": git_checkpoint::checkpoint_value(&checkpoint)}),
                )
            },
        ),
        CheckpointAction::List => {
            let listed =
                git_checkpoint::list_checkpoints(project_root).map_err(|error| anyhow!(error))?;
            Ok(json!({
                "checkpoints": listed.checkpoints.iter().map(git_checkpoint::checkpoint_value).collect::<Vec<_>>(),
                "invalid_metadata_count": listed.invalid_metadata_count,
                "disk_usage_bytes": listed.disk_usage_bytes,
            }))
        }
        CheckpointAction::Revert {
            id,
            confirm,
            expect_tree,
        } => {
            let plan =
                git_checkpoint::plan_revert(project_root, id).map_err(|error| anyhow!(error))?;
            if !confirm {
                return Ok(json!({
                    "status": "preview",
                    "checkpoint_id": id,
                    "observed_tree": plan.observed_tree,
                    "restore_paths": plan.restore_paths,
                    "delete_paths": plan.delete_paths,
                    "skipped_submodule_paths": plan.skipped_submodule_paths,
                    "head_moved_to": plan.head_moved_to,
                }));
            }
            if expect_tree.as_deref() != Some(plan.observed_tree.as_str()) {
                bail!("Working tree changed since the checkpoint preview; preview again before restoring");
            }
            let restored = git_checkpoint::apply_revert(&plan).map_err(|error| anyhow!(error))?;
            Ok(json!({
                "status": "restored",
                "checkpoint_id": id,
                "safety_checkpoint_id": restored.safety_checkpoint_id,
                "restored_paths": restored.restored_paths,
                "deleted_paths": restored.deleted_paths,
                "skipped_submodule_paths": restored.skipped_submodule_paths,
            }))
        }
    }
}

fn intent<'a>(action: &'a str, id: &'a str) -> MutationIntent<'a> {
    MutationIntent {
        subsystem: "checkpoints",
        action,
        target_kind: "checkpoint",
        target_id: id,
        scope: "project",
    }
}

#[cfg(test)]
#[path = "checkpoints_tests.rs"]
mod tests;
