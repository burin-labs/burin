//! Argument parsing for the review, restore, rewind, and checkpoint commands.
//!
//! Split out of the former 2975-line `commands/mod.rs`; dispatch still
//! enters through [`super::AppCommandContext`].

use burin_tui_util::git_checkpoint;

use crate::core::FsApplyMode;

/// How many affected paths a preview names before summarizing the rest. Long
/// enough to recognize your own work in the list, short enough to read.
const REVERT_PREVIEW_PATH_LIMIT: usize = 12;

/// Tell the user exactly what reverting would overwrite and delete, before
/// anything is touched. This is the whole point of the two-step revert: the
/// list below is the operation's complete blast radius.
pub(super) fn format_revert_preview(plan: &git_checkpoint::RevertPlan) -> String {
    let id = &plan.checkpoint.id;
    if plan.is_noop() {
        let mut settled = burin_tui_util::localized_format!(
            "Your files already match checkpoint {id}. Nothing to revert.",
            id = id
        );
        if !plan.skipped_submodule_paths.is_empty() {
            settled.push_str(&burin_tui_util::localized_format!(
                "\n\n{} submodule(s) do differ, and Burin does not rewrite nested checkouts:",
                plan.skipped_submodule_paths.len()
            ));
            for line in summarize_paths(&plan.skipped_submodule_paths) {
                settled.push('\n');
                settled.push_str(&line);
            }
        }
        return settled;
    }

    let mut lines = vec![burin_tui_util::localized_format!(
        "Reverting to checkpoint {id} ({}) would change {} file(s):",
        plan.checkpoint.source,
        plan.overwritten_path_count(),
        id = id
    )];
    if !plan.restore_paths.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "\nOverwrite {} file(s) with the checkpoint's version:",
            plan.restore_paths.len()
        ));
        lines.extend(summarize_paths(&plan.restore_paths));
    }
    if !plan.delete_paths.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "\nDelete {} file(s) that did not exist at the checkpoint:",
            plan.delete_paths.len()
        ));
        lines.extend(summarize_paths(&plan.delete_paths));
    }
    if !plan.skipped_submodule_paths.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "\nLeave {} submodule(s) alone; Burin does not rewrite nested checkouts:",
            plan.skipped_submodule_paths.len()
        ));
        lines.extend(summarize_paths(&plan.skipped_submodule_paths));
    }
    if plan.head_moved_to.is_some() {
        lines.push(
            burin_tui_util::localization::translate(
                "\nYour branch has moved since this checkpoint. Reverting restores file contents \
             only and leaves your commits where they are.",
            )
            .to_string(),
        );
    }
    lines.push(burin_tui_util::localized_format!("\nBurin saves a checkpoint of your current files first, so this is undoable.\nRun /checkpoint revert {id} confirm to go ahead.", id = id));
    lines.join("\n")
}

pub(super) fn format_revert_outcome(restored: &git_checkpoint::GitCheckpointRestore) -> String {
    let mut summary = burin_tui_util::localized_format!(
        "Reverted to checkpoint {}: {} file(s) overwritten, {} deleted.",
        restored.checkpoint.id,
        restored.restored_paths.len(),
        restored.deleted_paths.len()
    );
    if !restored.skipped_submodule_paths.is_empty() {
        summary.push_str(&burin_tui_util::localized_format!(
            " Left {} submodule(s) unchanged.",
            restored.skipped_submodule_paths.len()
        ));
    }
    summary.push_str(&burin_tui_util::localized_format!("\nYour files from before the revert are checkpoint {}. Preview undo with /checkpoint revert {}.",
        restored.safety_checkpoint_id, restored.safety_checkpoint_id));
    summary
}

fn summarize_paths(paths: &[String]) -> Vec<String> {
    let mut lines: Vec<String> = paths
        .iter()
        .take(REVERT_PREVIEW_PATH_LIMIT)
        .map(|path| format!("  {path}"))
        .collect();
    if let Some(remaining) = paths.len().checked_sub(REVERT_PREVIEW_PATH_LIMIT) {
        if remaining > 0 {
            lines.push(burin_tui_util::localized_format!(
                "  ... and {remaining} more",
                remaining = remaining
            ));
        }
    }
    lines
}

pub(super) fn format_checkpoint_list(listed: &git_checkpoint::GitCheckpointList) -> String {
    if listed.checkpoints.is_empty() {
        if listed.invalid_metadata_count == 0 {
            return burin_tui_util::localization::translate(
                "No Git checkpoints found for this workspace.",
            )
            .to_string();
        }
        return burin_tui_util::localized_format!("No valid Git checkpoints found for this workspace. Ignored {} invalid metadata file(s).",
            listed.invalid_metadata_count);
    }

    let mut lines = vec![burin_tui_util::localized_format!(
        "Git checkpoints ({} newest first, {} on disk):",
        listed.checkpoints.len(),
        git_checkpoint::format_disk_usage(listed.disk_usage_bytes)
    )];
    for checkpoint in &listed.checkpoints {
        let state = if checkpoint.dirty_status.trim().is_empty() {
            "clean"
        } else {
            "dirty"
        };
        let short_base = checkpoint.base_head.chars().take(8).collect::<String>();
        lines.push(burin_tui_util::localized_format!(
            "- {} | {} | {} | base {} | /checkpoint revert {}",
            checkpoint.id,
            checkpoint.source,
            state,
            short_base,
            checkpoint.id
        ));
    }
    if listed.invalid_metadata_count > 0 {
        lines.push(burin_tui_util::localized_format!(
            "Ignored {} invalid metadata file(s).",
            listed.invalid_metadata_count
        ));
    }
    lines.join("\n")
}

pub(super) fn staged_fs_paths(command: &str, args: &[String]) -> Result<Vec<String>, String> {
    let mut paths = Vec::new();
    for arg in args {
        match arg.as_str() {
            "--all" => {}
            "--help" | "-h" | "help" => {
                return Err(burin_tui_util::localized_format!(
                    "Usage: {command} [--all|<path> ...]",
                    command = command
                ));
            }
            other if other.starts_with('-') => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown {command} option '{other}'. Use {command} [--all|<path> ...].",
                    command = command,
                    other = other
                ));
            }
            _ => paths.push(arg.clone()),
        }
    }
    Ok(paths)
}

pub(super) enum ReviewAction {
    Apply { mode: Option<FsApplyMode> },
    Clear,
    ToggleStructural,
}

pub(super) fn parse_review_action(args: &[String]) -> Result<ReviewAction, String> {
    let Some(action) = args.first().map(String::as_str) else {
        return Err(review_usage());
    };
    match action {
        "apply" | "actuate" | "save" => parse_review_apply_args(&args[1..]),
        "clear" | "reset" => {
            if args.len() == 1 {
                Ok(ReviewAction::Clear)
            } else {
                Err(review_usage())
            }
        }
        "structural" | "syntax" => {
            if args.len() == 1 {
                Ok(ReviewAction::ToggleStructural)
            } else {
                Err(review_usage())
            }
        }
        "--help" | "-h" | "help" => Err(review_usage()),
        _ => Err(review_usage()),
    }
}

pub(super) fn parse_review_apply_args(args: &[String]) -> Result<ReviewAction, String> {
    let mut mode = None;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--mode" => {
                let Some(value) = args.get(index + 1) else {
                    return Err(burin_tui_util::localization::translate(
                        "Missing value for /review apply --mode.",
                    )
                    .to_string());
                };
                mode = Some(parse_review_mode(value)?);
                index += 2;
            }
            option if option.starts_with("--mode=") => {
                mode = Some(parse_review_mode(option.trim_start_matches("--mode="))?);
                index += 1;
            }
            "--live" => {
                mode = Some(FsApplyMode::Live);
                index += 1;
            }
            "--staged" => {
                mode = Some(FsApplyMode::Staged);
                index += 1;
            }
            "--help" | "-h" | "help" => return Err(review_usage()),
            option if option.starts_with('-') => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown /review apply option '{option}'. {}",
                    review_usage(),
                    option = option
                ));
            }
            _ => return Err(review_usage()),
        }
    }
    Ok(ReviewAction::Apply { mode })
}

pub(super) fn parse_review_mode(value: &str) -> Result<FsApplyMode, String> {
    FsApplyMode::parse(value).ok_or_else(|| {
        burin_tui_util::localized_format!(
            "Unknown /review apply mode '{value}'. Use live or staged.",
            value = value
        )
    })
}

pub(super) fn review_usage() -> String {
    burin_tui_util::localization::translate(
        "Usage: /review [apply [--mode live|staged|--live|--staged] | clear | structural]",
    )
    .to_string()
}

pub(super) struct RestoreToolCallArgs {
    pub(super) target: Option<String>,
    pub(super) mode: RestoreMode,
    pub(super) paths: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RestoreMode {
    Files,
    Convo,
    Both,
}

impl RestoreMode {
    pub(super) fn parse(value: &str) -> Option<Self> {
        match value {
            "files" | "file" | "fs" => Some(Self::Files),
            "convo" | "conversation" | "transcript" => Some(Self::Convo),
            "both" | "all" => Some(Self::Both),
            _ => None,
        }
    }

    pub(super) fn restores_files(self) -> bool {
        matches!(self, Self::Files | Self::Both)
    }

    pub(super) fn truncates_conversation(self) -> bool {
        matches!(self, Self::Convo | Self::Both)
    }
}

impl std::fmt::Display for RestoreMode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Files => f.write_str("files"),
            Self::Convo => f.write_str("convo"),
            Self::Both => f.write_str("both"),
        }
    }
}

pub(super) fn restore_tool_call_args(args: &[String]) -> Result<RestoreToolCallArgs, String> {
    let mut target = None;
    let mut mode = RestoreMode::Files;
    let mut paths = Vec::new();
    let mut index = 0;

    while index < args.len() {
        let arg = &args[index];
        match arg.as_str() {
            "--help" | "-h" | "help" => return Err(restore_usage()),
            "--mode" => {
                let Some(value) = args.get(index + 1) else {
                    return Err(burin_tui_util::localization::translate(
                        "Missing value for /restore --mode.",
                    )
                    .to_string());
                };
                mode = parse_restore_mode(value)?;
                index += 2;
            }
            option if option.starts_with("--mode=") => {
                let value = option.trim_start_matches("--mode=");
                mode = parse_restore_mode(value)?;
                index += 1;
            }
            option if option.starts_with("mode=") => {
                let value = option.trim_start_matches("mode=");
                mode = parse_restore_mode(value)?;
                index += 1;
            }
            option if option.starts_with('-') => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown /restore option '{option}'. {}",
                    restore_usage(),
                    option = option
                ));
            }
            _ if target.is_none() => {
                target = Some(arg.clone());
                index += 1;
            }
            _ => {
                paths.push(arg.clone());
                index += 1;
            }
        }
    }

    if mode == RestoreMode::Convo && !paths.is_empty() {
        return Err(burin_tui_util::localization::translate(
            "/restore --mode convo does not accept path filters.",
        )
        .to_string());
    }

    Ok(RestoreToolCallArgs {
        target,
        mode,
        paths,
    })
}

pub(super) fn parse_restore_mode(value: &str) -> Result<RestoreMode, String> {
    RestoreMode::parse(value).ok_or_else(|| {
        burin_tui_util::localized_format!(
            "Unknown /restore mode '{value}'. Use files, convo, or both.",
            value = value
        )
    })
}

pub(super) fn restore_usage() -> String {
    burin_tui_util::localization::translate("Usage: /restore [latest|<tool-call-id|index|name>] [path ...] [--mode <files|convo|both>|mode=<files|convo|both>]")
        .to_string()
}

pub(super) fn rewind_usage() -> String {
    burin_tui_util::localization::translate("Usage: /rewind").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn checkpoint(id: &str) -> git_checkpoint::GitCheckpoint {
        git_checkpoint::GitCheckpoint {
            id: id.to_string(),
            repo_root: PathBuf::from("/workspace"),
            base_head: "a".repeat(40),
            checkpoint_commit: "b".repeat(40),
            ref_name: format!("refs/burin/checkpoints/{id}"),
            storage: git_checkpoint::CheckpointStorage::Isolated,
            migration_pack: None,
            metadata_path: PathBuf::from("/workspace/.burin/checkpoints")
                .join(format!("{id}.json")),
            created_at_epoch_ms: 1,
            source: "tui-agent".to_string(),
            dirty_status: String::new(),
        }
    }

    fn plan(restore: &[&str], delete: &[&str]) -> git_checkpoint::RevertPlan {
        git_checkpoint::RevertPlan {
            checkpoint: checkpoint("cp-1"),
            observed_tree: "c".repeat(40),
            restore_paths: restore.iter().map(|p| (*p).to_string()).collect(),
            delete_paths: delete.iter().map(|p| (*p).to_string()).collect(),
            skipped_submodule_paths: Vec::new(),
            head_moved_to: None,
        }
    }

    /// The preview exists so a user can recognize their own work in the list
    /// before it is destroyed. Naming the deleted files is the whole feature.
    #[test]
    fn preview_names_the_files_a_revert_would_delete() {
        let preview = format_revert_preview(&plan(&["src/main.rs"], &["user-notes.md"]));

        assert!(preview.contains("user-notes.md"), "{preview}");
        assert!(preview.contains("src/main.rs"), "{preview}");
        assert!(preview.contains("Delete 1 file(s)"), "{preview}");
        assert!(
            preview.contains("/checkpoint revert cp-1 confirm"),
            "the preview must state how to go ahead: {preview}"
        );
        assert!(
            preview.contains("undoable"),
            "the preview must say the revert can be undone: {preview}"
        );
    }

    #[test]
    fn preview_summarizes_a_long_path_list_without_hiding_the_count() {
        let paths: Vec<String> = (0..30).map(|index| format!("src/file{index}.rs")).collect();
        let refs: Vec<&str> = paths.iter().map(String::as_str).collect();

        let preview = format_revert_preview(&plan(&refs, &[]));

        assert!(preview.contains("Overwrite 30 file(s)"), "{preview}");
        assert!(preview.contains("... and 18 more"), "{preview}");
    }

    #[test]
    fn preview_reports_a_moved_branch_and_promises_not_to_touch_it() {
        let mut moved = plan(&["src/main.rs"], &[]);
        moved.head_moved_to = Some("d".repeat(40));

        let preview = format_revert_preview(&moved);

        assert!(
            preview.contains("leaves your commits where they are"),
            "{preview}"
        );
    }

    #[test]
    fn preview_of_a_matching_tree_offers_nothing_to_confirm() {
        let preview = format_revert_preview(&plan(&[], &[]));

        assert!(preview.contains("already match"), "{preview}");
        assert!(
            !preview.contains("confirm"),
            "there is nothing to confirm when nothing would change: {preview}"
        );
    }

    /// After the fact, the user needs the undo point, not reassurance.
    #[test]
    fn outcome_states_the_checkpoint_that_undoes_the_revert() {
        let outcome = format_revert_outcome(&git_checkpoint::GitCheckpointRestore {
            checkpoint: checkpoint("cp-1"),
            safety_checkpoint_id: "cp-2".to_string(),
            restored_paths: vec!["src/main.rs".to_string()],
            deleted_paths: vec!["user-notes.md".to_string()],
            skipped_submodule_paths: Vec::new(),
        });

        assert!(
            outcome.contains("1 file(s) overwritten, 1 deleted"),
            "{outcome}"
        );
        assert!(
            outcome.contains("Preview undo with /checkpoint revert cp-2."),
            "the outcome must hand back a working undo: {outcome}"
        );
        assert!(
            !outcome.contains(" confirm"),
            "undo must show its own preview first"
        );
    }
}
