use clap::{Args, Subcommand};

/// Inspect and restore the same Git checkpoints used by the interactive TUI.
#[derive(Debug, Args)]
pub struct CheckpointArgs {
    #[command(subcommand)]
    pub action: CheckpointAction,
}

#[derive(Debug, Subcommand)]
pub enum CheckpointAction {
    /// Snapshot the current working tree without changing the branch or index.
    Create,
    /// List retained checkpoints.
    List,
    /// Preview restoring a checkpoint; apply only with confirmation of the previewed tree.
    Revert {
        id: String,
        /// Apply the restore. A safety checkpoint makes this restore undoable.
        #[arg(long, requires = "expect_tree")]
        confirm: bool,
        /// Working-tree hash returned by the preview. Refuse if the tree changed.
        #[arg(long, requires = "confirm")]
        expect_tree: Option<String>,
    },
}
