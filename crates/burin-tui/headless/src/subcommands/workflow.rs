//! `workflow` headless subcommand adapter.
//!
//! The local Harn orchestrator workflow-center implementation lives in the
//! shared `burin-tui-util` leaf crate so the interactive TUI and headless mode
//! cannot drift.

use anyhow::Result;
use serde_json::Value;

use crate::cli_harn::WorkflowArgs;

/// `workflow` entry point. The first token selects Harn's `supervisor` or
/// `crystallize` subtree.
pub fn run_workflow(project_root: &str, args: &WorkflowArgs) -> Result<Value> {
    burin_tui_util::workflow_supervisor::run_workflow_command(project_root, &args.argv)
}
