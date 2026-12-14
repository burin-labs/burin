use burin_tui_engine::AcpClientTransport;
use burin_tui_host::session_inputs::{
    InputKind, InputLifetime, InputPreferences, InputRetention, InputUsage, SessionInputManager,
};

use crate::core::{App, PendingCredentialEntry, PendingCredentialTarget};

fn now_ms() -> u64 {
    u64::try_from(burin_tui_util::usage_store::current_epoch_ms()).unwrap_or_default()
}

pub(super) fn run(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    command: &str,
    args: &[String],
) -> Result<String, String> {
    let kind = if command == "/variables" {
        InputKind::Variable
    } else {
        InputKind::Secret
    };
    let action = args.first().map(String::as_str).unwrap_or("list");
    match action {
        "list" if args.len() <= 1 => {
            let entries = app.session_inputs.list(now_ms());
            let mut lines = vec![burin_tui_util::localization::translate(
                "Secrets & variables in this conversation",
            )
            .to_string()];
            for entry in entries.into_iter().filter(|entry| entry.spec.kind == kind) {
                let lifetime = match entry.spec.lifetime {
                    InputLifetime::Session => {
                        burin_tui_util::localization::translate("this session").to_string()
                    }
                    InputLifetime::Saved => {
                        burin_tui_util::localization::translate("saved securely").to_string()
                    }
                    InputLifetime::Until { unix_ms } => burin_tui_util::localized_format!(
                        "{} minutes left",
                        unix_ms.saturating_sub(now_ms()).div_ceil(60_000)
                    ),
                };
                let websites = match entry.spec.usage {
                    InputUsage::SessionTools => {
                        burin_tui_util::localization::translate("session tools").to_string()
                    }
                    InputUsage::Websites { origins } => origins.join(", "),
                };
                let value = entry
                    .value
                    .map(|value| format!(" = {value}"))
                    .unwrap_or_default();
                lines.push(format!(
                    "  {}{value}, {lifetime}, {websites}",
                    entry.spec.name
                ));
            }
            if lines.len() == 1 {
                lines.push(burin_tui_util::localization::translate("  No entries yet.").into());
            }
            lines.push(burin_tui_util::localized_format!(
                "{command} add NAME, {command} remove NAME, {command} saved",
                command = command
            ));
            Ok(lines.join("\n"))
        }
        "add" | "replace" => {
            let name = args.get(1).ok_or_else(|| usage(command))?.clone();
            let preferences = app
                .session_inputs
                .preferences()
                .map_err(|error| error.to_string())?;
            let existing = if action == "replace" {
                app.session_inputs
                    .list(now_ms())
                    .into_iter()
                    .find(|entry| entry.spec.name == name)
            } else {
                None
            };
            let options = parse_options(&args[2..], command)?;
            let retention = options
                .retention
                .clone()
                .unwrap_or(preferences.default_retention);
            let erase_clipboard = options
                .erase_clipboard
                .unwrap_or(preferences.erase_clipboard_after_adding && kind == InputKind::Secret);
            let websites = options.websites.unwrap_or_else(|| {
                existing
                    .as_ref()
                    .and_then(|entry| match &entry.spec.usage {
                        InputUsage::Websites { origins } => Some(origins.clone()),
                        _ => None,
                    })
                    .unwrap_or_default()
            });
            let mut spec =
                SessionInputManager::spec(name.clone(), kind, retention, websites, now_ms())
                    .map_err(|error| error.to_string())?;
            if options.retention.is_none() {
                if let Some(existing) = existing {
                    spec.lifetime = existing.spec.lifetime;
                }
            }
            app.interrupt_in_flight(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Could not stop the current turn. Try again before replacing an input.",
                )
                .to_string()
            })?;
            app.composer.clear();
            app.composer_menu = None;
            app.pending_credential_entry = Some(PendingCredentialEntry {
                target: PendingCredentialTarget::SessionInput {
                    spec,
                    replace: action == "replace",
                    erase_clipboard,
                    paste_digest: None,
                },
            });
            let checked = if erase_clipboard { "x" } else { " " };
            let visibility = match kind {
                InputKind::Secret => burin_tui_util::localization::translate(
                    "The value is hidden and stays out of chat history.",
                ),
                InputKind::Variable => burin_tui_util::localization::translate(
                    "Hidden while you type; visible to the agent after adding.",
                ),
            };
            Ok(burin_tui_util::localized_format!("Enter {name} below. {visibility}\n[{checked}] Erase clipboard after adding, Ctrl+G to change\nCtrl+V to paste, Enter to add, Esc to cancel", checked = checked, name = name, visibility = visibility))
        }
        "remove" if args.len() == 2 => {
            app.interrupt_in_flight(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Could not stop the current turn. Try again before removing this input.",
                )
                .to_string()
            })?;
            let removed = app.session_inputs.remove(&args[1]);
            app.sync_session_inputs(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Removed locally. Use /secrets retry to update the harness.",
                )
                .to_string()
            })?;
            Ok(if removed {
                burin_tui_util::localized_format!(
                    "Removed {} from this conversation. A saved copy, if any, is unchanged.",
                    args[1]
                )
            } else {
                burin_tui_util::localization::translate("That name is not in this conversation.")
                    .into()
            })
        }
        "saved" if args.len() == 1 => {
            let entries = app
                .session_inputs
                .saved(now_ms())
                .map_err(|error| error.to_string())?;
            let mut lines = vec![burin_tui_util::localization::translate(
                "Saved securely, available to add by name:",
            )
            .to_string()];
            lines.extend(
                entries
                    .into_iter()
                    .filter(|entry| entry.spec.kind == kind)
                    .map(|entry| format!("  {}", entry.spec.name)),
            );
            if lines.len() == 1 {
                lines.push(burin_tui_util::localization::translate("  No saved entries.").into());
            }
            lines.push(burin_tui_util::localized_format!(
                "{command} use NAME, {command} forget NAME",
                command = command
            ));
            Ok(lines.join("\n"))
        }
        "use" if args.len() == 2 => {
            app.interrupt_in_flight(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Could not stop the current turn. Try again before adding this input.",
                )
                .to_string()
            })?;
            app.session_inputs
                .use_saved(&args[1], Some(kind), false, now_ms())
                .map_err(|error| error.to_string())?;
            app.sync_session_inputs(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Added locally. Use /secrets retry to update the harness.",
                )
                .to_string()
            })?;
            Ok(burin_tui_util::localized_format!(
                "Added {} to this conversation.",
                args[1]
            ))
        }
        "forget" if args.len() == 2 => {
            app.session_inputs
                .delete_saved(&args[1])
                .map_err(|error| error.to_string())?;
            Ok(burin_tui_util::localized_format!("Deleted the saved copy of {}. Remove it separately to stop using it in this conversation.", args[1]))
        }
        "retry" if args.len() == 1 => {
            app.sync_session_inputs(transport).map_err(|_| {
                burin_tui_util::localization::translate(
                    "Could not share these inputs with the harness. Your message remains queued.",
                )
                .to_string()
            })?;
            Ok(burin_tui_util::localization::translate(
                "Sharing the current inputs with the harness.",
            )
            .into())
        }
        "defaults" => {
            let options = parse_options(&args[1..], command)?;
            if options.websites.is_some() {
                return Err(usage(command));
            }
            let preferences = match (options.retention, options.erase_clipboard) {
                (Some(default_retention), Some(erase_clipboard_after_adding)) => InputPreferences {
                    default_retention,
                    erase_clipboard_after_adding,
                },
                (retention, erase) => {
                    let prior = app
                        .session_inputs
                        .preferences()
                        .map_err(|error| error.to_string())?;
                    InputPreferences {
                        default_retention: retention.unwrap_or(prior.default_retention),
                        erase_clipboard_after_adding: erase
                            .unwrap_or(prior.erase_clipboard_after_adding),
                    }
                }
            };
            if args.len() > 1 {
                app.session_inputs
                    .save_preferences(preferences.clone())
                    .map_err(|error| error.to_string())?;
            }
            let lifetime = match preferences.default_retention {
                InputRetention::Session => {
                    burin_tui_util::localization::translate("this session").into()
                }
                InputRetention::Duration { minutes } => {
                    burin_tui_util::localized_format!("{minutes} minutes", minutes = minutes)
                }
                InputRetention::Saved => {
                    burin_tui_util::localization::translate("saved securely").into()
                }
            };
            let clipboard = super::util::enabled_word(preferences.erase_clipboard_after_adding);
            Ok(burin_tui_util::localized_format!("New entries: {lifetime}. Erase clipboard after adding: {clipboard}. These defaults are shared with the IDE.", clipboard = clipboard, lifetime = lifetime))
        }
        _ => Err(usage(command)),
    }
}

#[derive(Default)]
struct EntryOptions {
    retention: Option<InputRetention>,
    websites: Option<Vec<String>>,
    erase_clipboard: Option<bool>,
}

fn parse_options(args: &[String], command: &str) -> Result<EntryOptions, String> {
    let mut parsed = EntryOptions::default();
    let mut options = args.iter();
    while let Some(option) = options.next() {
        match option.as_str() {
            "--session" => parsed.retention = Some(InputRetention::Session),
            "--save" => parsed.retention = Some(InputRetention::Saved),
            "--minutes" => {
                let minutes = options
                    .next()
                    .and_then(|value| value.parse::<u32>().ok())
                    .ok_or_else(|| usage(command))?;
                parsed.retention = Some(InputRetention::Duration { minutes });
            }
            "--website" => parsed
                .websites
                .get_or_insert_default()
                .push(options.next().ok_or_else(|| usage(command))?.clone()),
            "--all-uses" => parsed.websites = Some(Vec::new()),
            "--keep-clipboard" => parsed.erase_clipboard = Some(false),
            "--erase-clipboard" => parsed.erase_clipboard = Some(true),
            _ => return Err(usage(command)),
        }
    }
    Ok(parsed)
}

fn usage(command: &str) -> String {
    burin_tui_util::localized_format!("Usage: {command} [list|saved] | {command} add|replace NAME [--session|--minutes N|--save] [--website HOST|--all-uses] [--keep-clipboard|--erase-clipboard] | {command} defaults [--session|--minutes N|--save] [--keep-clipboard|--erase-clipboard] | {command} remove|use|forget NAME | {command} retry. Enter values only in the hidden input field.", command = command)
}
