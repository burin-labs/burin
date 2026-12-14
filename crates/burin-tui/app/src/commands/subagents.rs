//! `/subagents` — listing handles and resuming, stopping, or taking one over.
//!
//! Split out of the former 2975-line `commands/mod.rs`; dispatch still
//! enters through [`super::AppCommandContext`].

use burin_tui_commands::CommandResult;
use burin_tui_state::Overlay as UiOverlay;
use burin_tui_util::harn_driver;
use serde_json::{json, Map};

use crate::core::subagent_takeover_prompt;

use super::services::{
    first_positional_arg, flag_value, has_flag, strip_usage_sentinel, subagent_action_notice,
    subagents_refresh_notice, subagents_usage,
};

use super::*;

impl AppCommandContext<'_> {
    pub(super) fn subagents_action(&mut self, args: &[String]) -> CommandResult {
        let action = args.first().map(String::as_str).unwrap_or("refresh");
        match action {
            "list" | "refresh" | "status" => {
                self.app.open_overlay(UiOverlay::Subagents);
                Ok(Some(subagents_refresh_notice(
                    self.app.overlay_data.subagents.total_workers,
                    self.app.overlay_data.subagents.empty_message.as_str(),
                )))
            }
            "pause" => {
                self.run_subagent_handle_action("subagents-pause", "pause", &args[1..], true)
            }
            "resume" => self.subagents_resume(&args[1..]),
            "cancel" => {
                self.run_subagent_handle_action("subagents-cancel", "cancel", &args[1..], true)
            }
            "stop" | "graceful-stop" => self.subagents_stop(&args[1..]),
            "parent-takeover" => self.subagents_takeover("parent"),
            "user-takeover" | "me-takeover" => self.subagents_takeover("user"),
            "takeover" => {
                let target = args.get(1).map(String::as_str).unwrap_or("parent");
                self.subagents_takeover(target)
            }
            _ => Err(subagents_usage()),
        }
    }

    pub(super) fn run_subagent_handle_action(
        &mut self,
        pipeline_key: &str,
        action: &str,
        args: &[String],
        needs_reason: bool,
    ) -> CommandResult {
        let handle = first_positional_arg(args).ok_or_else(|| {
            burin_tui_util::localized_format!(
                "Usage: /subagents {action} <handle>",
                action = action
            )
        })?;
        let mut extra = Map::new();
        extra.insert("handle".to_string(), json!(handle));
        if needs_reason {
            let default_reason =
                burin_tui_util::localized_format!("{action} requested via TUI", action = action);
            extra.insert(
                "reason".to_string(),
                json!(flag_value(args, "--reason").unwrap_or(&default_reason)),
            );
        }
        let result = harn_driver::run_pipeline(
            &self.app.project_root,
            pipeline_key,
            &[action.to_string()],
            true,
            &extra,
        )
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        self.app.ui.set_overlay(UiOverlay::Subagents);
        self.app.picker = None;
        Ok(Some(subagent_action_notice(action, handle, &result, false)))
    }

    pub(super) fn subagents_resume(&mut self, args: &[String]) -> CommandResult {
        let handle = first_positional_arg(args).ok_or_else(|| {
            burin_tui_util::localization::translate("Usage: /subagents resume <handle>").to_string()
        })?;
        let mut extra = Map::new();
        extra.insert("handle".to_string(), json!(handle));
        extra.insert(
            "continue_transcript".to_string(),
            json!(!has_flag(args, "--no-continue") && !has_flag(args, "--no-continue-transcript")),
        );
        if let Some(input) = flag_value(args, "--input") {
            extra.insert("input".to_string(), json!(input));
        }
        let result = harn_driver::run_pipeline(
            &self.app.project_root,
            "subagents-resume",
            &["resume".to_string()],
            true,
            &extra,
        )
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        self.app.ui.set_overlay(UiOverlay::Subagents);
        self.app.picker = None;
        Ok(Some(subagent_action_notice(
            "resume", handle, &result, false,
        )))
    }

    pub(super) fn subagents_stop(&mut self, args: &[String]) -> CommandResult {
        let handle = first_positional_arg(args).ok_or_else(|| {
            burin_tui_util::localization::translate("Usage: /subagents stop <handle>").to_string()
        })?;
        let mut extra = Map::new();
        extra.insert("handle".to_string(), json!(handle));
        let graceful = !has_flag(args, "--hard") && !has_flag(args, "--no-graceful");
        extra.insert("graceful".to_string(), json!(graceful));
        extra.insert(
            "reason".to_string(),
            json!(
                flag_value(args, "--reason").unwrap_or(burin_tui_util::localization::translate(
                    "stop requested via TUI"
                ))
            ),
        );
        let result = harn_driver::run_pipeline(
            &self.app.project_root,
            "subagents-stop",
            &["stop".to_string()],
            true,
            &extra,
        )
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
        let recorded = graceful && self.app.record_subagent_handoff(&result);
        self.app.ui.set_overlay(UiOverlay::Subagents);
        self.app.picker = None;
        Ok(Some(subagent_action_notice(
            "stop", handle, &result, recorded,
        )))
    }

    pub(super) fn subagents_takeover(&mut self, target: &str) -> CommandResult {
        let Some(handoff) = self.app.overlay_data.subagents.last_handoff.clone() else {
            return Err(burin_tui_util::localization::translate(
                "No graceful-stop handoff is available. Run /subagents stop <handle> first.",
            )
            .to_string());
        };
        let target = match target {
            "parent" | "agent" => "parent",
            "me" | "user" | "human" => "user",
            _ => {
                return Err(burin_tui_util::localization::translate(
                    "Usage: /subagents takeover parent|me",
                )
                .to_string())
            }
        };
        let prompt = subagent_takeover_prompt(&handoff, target);
        if target == "parent" {
            if self.app.session_id.is_none() {
                return Err(burin_tui_util::localization::translate(
                    "No active parent session is available for takeover.",
                )
                .to_string());
            }
            self.app
                .submit_text(self.transport, &prompt)
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "failed to submit takeover prompt: {error}",
                        error = error
                    )
                })?;
            Ok(Some(burin_tui_util::localized_format!(
                "Submitted parent takeover for subagent {}.",
                handoff.handle
            )))
        } else {
            self.app.composer.set_text(&prompt);
            self.app.close_overlay();
            Ok(Some(burin_tui_util::localized_format!(
                "Staged user takeover prompt for subagent {}.",
                handoff.handle
            )))
        }
    }
}
