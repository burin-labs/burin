//! App-owned command dispatch for copied, expanded, restored and peeked tool output.

use burin_tui_commands::{CommandContext, CommandResult};
use burin_tui_state::{MessageRole, Overlay as UiOverlay};
use burin_tui_util::format::format_bytes;

use super::super::review::{
    restore_tool_call_args, rewind_usage, RestoreMode, RestoreToolCallArgs,
};
use super::super::util::{self, parse_toggle_arg, ToggleArg};
use super::super::AppCommandContext;
use super::{
    copy_assistant_message_to_clipboard, copy_code_blocks_to_clipboard, copy_message_to_clipboard,
    copy_tool_call_to_clipboard, copy_transcript_to_clipboard, expanded_tool_call_notice,
    open_paste_in_pager, open_peeked_diff_in_pager, open_spooled_tool_output, parse_block_selector,
    peek_tool_call_notice, resolve_paste_chip, resolve_tool_call, show_paste_notice,
    tool_call_list_notice, ToolCallTargetKind,
};
use crate::core::PendingCommandResponse;

pub(in crate::commands) fn run(
    context: &mut AppCommandContext<'_>,
    command: &str,
    args: &[String],
) -> CommandResult {
    match command {
        "/copy" => {
            let target = match args.first().map(String::as_str) {
                Some("all" | "transcript" | "conversation" | "chat") => {
                    let outcome = copy_transcript_to_clipboard(&context.app.timeline)?;
                    return Ok(Some(burin_tui_util::localized_format!(
                        "Copied {} from transcript messages: {}.",
                        format_bytes(outcome.bytes as u64),
                        outcome.message_count
                    )));
                }
                Some("code") => {
                    let selector = match args.get(1).map(String::as_str) {
                        None => None,
                        Some(raw) => Some(parse_block_selector(raw).ok_or_else(|| {
                            burin_tui_util::localized_format!("Invalid code-block number {raw:?}; use /copy code or /copy code <n>.", raw = raw)
                        })?),
                    };
                    let outcome = copy_code_blocks_to_clipboard(&context.app.timeline, selector)?;
                    let bytes = format_bytes(outcome.bytes as u64);
                    let message_id = &outcome.message_id;
                    let count = outcome.total_blocks;
                    return Ok(Some(match selector {
                        Some(n) => burin_tui_util::localized_format!(
                            "Copied code block {block} of {count} from assistant message {message_id} ({bytes}).",
                            block = n, count = count, message_id = message_id, bytes = bytes
                        ),
                        None => burin_tui_util::localized_format!(
                            "Copied code blocks from assistant message {message_id}: {count} ({bytes}).",
                            message_id = message_id, count = count, bytes = bytes
                        ),
                    }));
                }
                Some("assistant" | "message" | "response") => {
                    let outcome = copy_assistant_message_to_clipboard(
                        &context.app.timeline,
                        args.get(1).map(String::as_str),
                    )?;
                    return Ok(Some(burin_tui_util::localized_format!(
                        "copied {} from assistant message {}",
                        format_bytes(outcome.bytes as u64),
                        outcome.message_id
                    )));
                }
                Some("user" | "prompt") => {
                    let outcome = copy_message_to_clipboard(
                        &context.app.timeline,
                        MessageRole::User,
                        args.get(1).map(String::as_str),
                    )?;
                    return Ok(Some(burin_tui_util::localized_format!(
                        "copied {} from user message {}",
                        format_bytes(outcome.bytes as u64),
                        outcome.message_id
                    )));
                }
                Some("tool" | "tool-call" | "toolcall") => args.get(1).map(String::as_str),
                raw_target => raw_target,
            };
            let Some(entry) = resolve_tool_call(
                &context.app.timeline,
                target,
                ToolCallTargetKind::Expandable,
            ) else {
                return Err(target
                    .map(|target| {
                        burin_tui_util::localized_format!(
                            "No tool call found for {target}.",
                            target = target
                        )
                    })
                    .unwrap_or_else(|| {
                        burin_tui_util::localization::translate("No tool call output to copy yet.")
                            .to_string()
                    }));
            };
            let outcome = copy_tool_call_to_clipboard(&context.app.project_root, entry)?;
            let message = if let Some(path) = outcome.spooled_path {
                burin_tui_util::localized_format!(
                    "copied {} from {path}",
                    format_bytes(outcome.bytes as u64),
                    path = path
                )
            } else {
                burin_tui_util::localized_format!("copied {}", format_bytes(outcome.bytes as u64))
            };
            Ok(Some(message))
        }
        "/expand" => {
            let subcommand = args.first().map(String::as_str).unwrap_or("latest");
            match subcommand {
                "all" => Ok(Some(tool_call_list_notice(&context.app.timeline))),
                "open" => {
                    let target = args.get(1).map(String::as_str).unwrap_or("latest");
                    let entry = resolve_tool_call(
                        &context.app.timeline,
                        Some(target),
                        ToolCallTargetKind::Spooled,
                    )
                    .ok_or_else(|| {
                        if target == "latest" || target == "last" {
                            burin_tui_util::localization::translate(
                                "No saved tool output to open yet.",
                            )
                            .to_string()
                        } else {
                            burin_tui_util::localized_format!(
                                "No saved tool output found for {target}.",
                                target = target
                            )
                        }
                    })?;
                    open_spooled_tool_output(&context.app.project_root, entry).map(Some)
                }
                "none" | "off" | "collapse" => {
                    let cleared = context.app.timeline.clear_expanded_tool_calls();
                    if cleared == 0 {
                        Ok(Some(
                            burin_tui_util::localization::translate(
                                "No expanded tool-call rows are open.",
                            )
                            .to_string(),
                        ))
                    } else {
                        Ok(Some(burin_tui_util::localized_format!(
                            "Collapsed expanded tool-call rows: {cleared}.",
                            cleared = cleared
                        )))
                    }
                }
                target => {
                    let (row_key, notice) = {
                        let entry = resolve_tool_call(
                            &context.app.timeline,
                            Some(target),
                            ToolCallTargetKind::Expandable,
                        )
                        .ok_or_else(|| {
                            if target == "latest" || target == "last" {
                                burin_tui_util::localization::translate(
                                    "No tool call output to expand yet.",
                                )
                                .to_string()
                            } else {
                                burin_tui_util::localized_format!(
                                    "No tool call output found for {target}.",
                                    target = target
                                )
                            }
                        })?;
                        (
                            entry.row_key,
                            expanded_tool_call_notice(&context.app.project_root, entry)?,
                        )
                    };
                    context.app.timeline.set_tool_expanded(row_key, true);
                    Ok(Some(burin_tui_util::localized_format!("{notice}\n\nExpanded row pinned in the transcript. Use /expand none to collapse pinned rows.", notice = notice)))
                }
            }
        }
        "/peek" => {
            let first = args.first().map(String::as_str).unwrap_or("latest");
            // Collapse: clear every pinned inline diff peek.
            if matches!(first, "none" | "off" | "collapse") {
                let cleared = context.app.timeline.clear_peeked_tool_calls();
                return if cleared == 0 {
                    Ok(Some(
                        burin_tui_util::localization::translate("No inline diff peeks are pinned.")
                            .to_string(),
                    ))
                } else {
                    Ok(Some(burin_tui_util::localized_format!(
                        "Collapsed pinned inline diff peeks: {cleared}.",
                        cleared = cleared
                    )))
                };
            }
            // Pager handoff: spool the resident diff to disk and open it.
            if first == "open" {
                let target = args.get(1).map(String::as_str).unwrap_or("latest");
                let entry = resolve_tool_call(
                    &context.app.timeline,
                    Some(target),
                    ToolCallTargetKind::Diff,
                )
                .ok_or_else(|| {
                    if target == "latest" || target == "last" {
                        burin_tui_util::localization::translate("No edit tool call to peek yet.")
                            .to_string()
                    } else {
                        burin_tui_util::localized_format!(
                            "No diff preview found for {target}.",
                            target = target
                        )
                    }
                })?;
                return open_peeked_diff_in_pager(&context.app.project_root, entry).map(Some);
            }
            // `full`/`compact` keep the one-shot notice (no pin); a bare
            // target pins a persistent inline peek.
            let one_shot = matches!(first, "compact" | "full");
            let full = first == "full";
            let target = if one_shot {
                args.get(1).map(String::as_str).unwrap_or("latest")
            } else {
                first
            };
            let (row_key, notice) = {
                let entry = resolve_tool_call(
                    &context.app.timeline,
                    Some(target),
                    ToolCallTargetKind::Diff,
                )
                .ok_or_else(|| {
                    if target == "latest" || target == "last" {
                        burin_tui_util::localization::translate("No edit tool call to peek yet.")
                            .to_string()
                    } else {
                        burin_tui_util::localized_format!(
                            "No diff preview found for {target}.",
                            target = target
                        )
                    }
                })?;
                (entry.row_key, peek_tool_call_notice(entry, full))
            };
            if one_shot {
                return Ok(Some(notice));
            }
            context.app.timeline.set_tool_peeked(row_key, true);
            Ok(Some(burin_tui_util::localized_format!("{notice}\n\nDiff peek pinned in the transcript. Use /peek none to collapse, or /peek open to read a very large diff in your pager.", notice = notice)))
        }
        "/restore" => {
            let RestoreToolCallArgs {
                target,
                mode,
                paths,
            } = restore_tool_call_args(args)?;
            let Some(session_id) = context.app.session_id.clone() else {
                return Err(burin_tui_util::localization::translate(
                    "No active session yet — engine still starting.",
                )
                .to_string());
            };
            let target_label = target.as_deref().unwrap_or("latest");
            let (tool_call_id, tool_name, row_key) = {
                let entry = resolve_tool_call(
                    &context.app.timeline,
                    target.as_deref(),
                    ToolCallTargetKind::Any,
                )
                .ok_or_else(|| {
                    if context.app.timeline.tool_calls().next().is_none() {
                        burin_tui_util::localization::translate("No tool call to restore yet.")
                            .to_string()
                    } else {
                        burin_tui_util::localized_format!(
                            "No tool call found for {target_label}.",
                            target_label = target_label
                        )
                    }
                })?;
                (entry.id.clone(), entry.name.clone(), entry.row_key)
            };
            let keep_first = if mode.truncates_conversation() {
                Some(
                    context
                        .app
                        .timeline
                        .message_count_before_tool_call(row_key)
                        .ok_or_else(|| {
                            burin_tui_util::localized_format!(
                                "Could not find transcript prefix for tool call {tool_call_id}.",
                                tool_call_id = tool_call_id
                            )
                        })?,
                )
            } else {
                None
            };
            if mode.restores_files() {
                let request_id = context
                    .transport
                    .request(
                        burin_tui_protocol::method::SESSION_RESTORE_TOOL_CALL,
                        burin_tui_protocol::session_restore_tool_call_params(
                            &session_id,
                            &tool_call_id,
                            &paths,
                        ),
                    )
                    .map_err(|error| {
                        burin_tui_util::localized_format!(
                            "failed to restore Harn tool call: {error}",
                            error = error
                        )
                    })?;
                context.app.track_command_response(
                    request_id,
                    PendingCommandResponse::RestoreToolCall {
                        tool_call_id: tool_call_id.clone(),
                    },
                );
            }
            if let Some(keep_first) = keep_first {
                context
                    .transport
                    .request(
                        burin_tui_protocol::method::SESSION_TRUNCATE,
                        burin_tui_protocol::session_truncate_params(
                            &session_id,
                            keep_first,
                            "restore_tool_call",
                        ),
                    )
                    .map_err(|error| {
                        burin_tui_util::localized_format!(
                            "failed to truncate Harn session: {error}",
                            error = error
                        )
                    })?;
            }
            let scope = match mode {
                RestoreMode::Files | RestoreMode::Both if paths.is_empty() => {
                    burin_tui_util::localization::translate("all captured paths").to_string()
                }
                RestoreMode::Files | RestoreMode::Both => {
                    burin_tui_util::localized_format!("{} selected path(s)", paths.len())
                }
                RestoreMode::Convo => {
                    burin_tui_util::localization::translate("conversation transcript").to_string()
                }
            };
            let completion = match mode {
                RestoreMode::Files => {
                    burin_tui_util::localization::translate("restored and skipped paths")
                }
                RestoreMode::Convo => {
                    burin_tui_util::localization::translate("transcript truncation")
                }
                RestoreMode::Both => burin_tui_util::localization::translate(
                    "restored paths and transcript truncation",
                ),
            };
            Ok(Some(burin_tui_util::localized_format!("Requested {mode} restore of {tool_name} ({tool_call_id}) for {scope}. Harn will report {completion} when it completes.", completion = completion, mode = mode, scope = scope, tool_call_id = tool_call_id, tool_name = tool_name)))
        }
        "/retry" => {
            crate::core::retry_unanswered_prompt(context.app, context.transport)
                .map_err(|error| error.to_string())?;
            Ok(None)
        }
        "/rewind" => {
            // One rewind flow: the same message picker Esc Esc opens.
            if !args.is_empty() {
                return Err(rewind_usage());
            }
            context.app.open_rewind_picker();
            Ok(None)
        }
        "/debug" => {
            let action = parse_toggle_arg(command, args)?;
            match action {
                ToggleArg::Toggle => context.app.ui.toggle_debug(),
                ToggleArg::Set(enabled) => context.app.ui.set_debug_enabled(enabled),
                ToggleArg::Status => {}
            }
            context.app.open_overlay(UiOverlay::Debug);
            Ok(Some(burin_tui_util::localized_format!(
                "Debug surface {}.",
                util::enabled_word(context.app.ui.debug_enabled())
            )))
        }
        "/show-paste" => {
            // Default opens the full paste in the user's pager/opener
            // (spooled to disk); `preview` keeps the bounded inline preview.
            let (preview_only, target) = match args.first().map(String::as_str) {
                Some("preview" | "inline") => (true, args.get(1).map(String::as_str)),
                Some("open" | "pager") => (false, args.get(1).map(String::as_str)),
                raw => (false, raw),
            };
            let chip =
                resolve_paste_chip(context.app.composer.pastes(), target).ok_or_else(|| {
                    target
                    .map(|target| burin_tui_util::localized_format!("No coalesced composer paste found for {target}.", target = target))
                    .unwrap_or_else(|| {
                        burin_tui_util::localization::translate("No coalesced composer paste is available. Paste a large payload first.")
                            .to_string()
                    })
                })?;
            if preview_only {
                Ok(Some(show_paste_notice(chip)))
            } else {
                open_paste_in_pager(&context.app.project_root, chip).map(Some)
            }
        }
        _ => context.not_wired(command, ""),
    }
}
