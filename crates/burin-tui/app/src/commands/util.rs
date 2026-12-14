//! Small shared parse/format helpers used across the command-context impl:
//! spend-limit parsing, approval-mode parsing, usage notices,
//! model-selector parsing, and the generic toggle-argument grammar.

use serde_json::Value;

use burin_tui_permissions::permission_policy::{
    approval_rung, interactive_approval_rungs, ApprovalRung,
};
use burin_tui_state::SpendLimits;
use burin_tui_util::notification_config::{self, NotificationChannels, NotificationConfig};
use burin_tui_util::usage_store::{
    current_epoch_ms, project_usage_store_path, read_records, rollup_records, usage_rollup_totals,
    UsageRollupRow, UsageWindow,
};

use crate::core::App;

/// Parse a `/limit` argument into a [`SpendLimits`] mutation, or an error
/// message (burin#1480). Accepted forms (case-insensitive):
/// - `$2.50` / `2.50` — a USD cost cap,
/// - `50000tok` / `50000 tok` / `50k` — a token cap,
/// - `off` / `none` — clear all caps.
///
/// Returns `Ok(None)` for an empty arg list (the "show current" case, handled
/// by the caller). A parsed value *replaces* the prior limits.
pub(super) fn parse_limit_args(args: &[String]) -> Result<Option<SpendLimits>, String> {
    if args.is_empty() {
        return Ok(None);
    }
    let joined = args.join("").to_ascii_lowercase();
    if joined == "off" || joined == "none" || joined == "0" {
        return Ok(Some(SpendLimits::default()));
    }
    // Token cap: a number suffixed with `tok`/`tokens`/`k`.
    if let Some(stripped) = joined
        .strip_suffix("tokens")
        .or_else(|| joined.strip_suffix("tok"))
    {
        let tokens = stripped.parse::<u64>().map_err(|_| {
            burin_tui_util::localized_format!(
                "Invalid token cap '{stripped}'. Use e.g. /limit 50000tok.",
                stripped = stripped
            )
        })?;
        if tokens == 0 {
            return Ok(Some(SpendLimits::default()));
        }
        return Ok(Some(SpendLimits {
            max_cost_usd: None,
            max_tokens: Some(tokens),
        }));
    }
    if let Some(stripped) = joined.strip_suffix('k') {
        if let Ok(thousands) = stripped.parse::<u64>() {
            if thousands == 0 {
                return Ok(Some(SpendLimits::default()));
            }
            return Ok(Some(SpendLimits {
                max_cost_usd: None,
                max_tokens: Some(thousands.saturating_mul(1000)),
            }));
        }
    }
    // Otherwise a USD cost cap, with an optional leading `$`.
    let cost_text = joined.strip_prefix('$').unwrap_or(&joined);
    let cost = cost_text.parse::<f64>().map_err(|_| {
        burin_tui_util::localized_format!(
            "Invalid spend cap '{cost_text}'. Use e.g. /limit $1.50.",
            cost_text = cost_text
        )
    })?;
    if cost < 0.0 || !cost.is_finite() {
        return Err(burin_tui_util::localization::translate(
            "Spend cap must be a non-negative dollar amount.",
        )
        .to_string());
    }
    if cost == 0.0 {
        return Ok(Some(SpendLimits::default()));
    }
    Ok(Some(SpendLimits {
        max_cost_usd: Some(cost),
        max_tokens: None,
    }))
}

/// Resolve a `/approve` word to a rung, or explain what the ladder spells.
///
/// The approval ladder in `burin-tui-permissions` is the only table consulted.
/// Before bc#8752 this function held a second, four-entry table of its own, so
/// `/approve auto-review` was refused as unknown and `/approve yolo` landed on
/// `auto` — the neighbouring rung, with a person still answering — while
/// reporting that it had worked.
pub(super) fn parse_approval_rung(raw: &str) -> Result<ApprovalRung, String> {
    approval_rung(raw).ok_or_else(|| {
        burin_tui_util::localized_format!(
            "Unknown approval mode '{}'.\n{}",
            raw.trim(),
            approval_mode_help_text()
        )
    })
}

/// One `/approve <name> — summary` line per offerable rung, in ladder order.
///
/// The prose comes off the rung row, so a rung added to the ladder appears in
/// this help without an edit here.
pub(super) fn approval_rung_lines() -> String {
    interactive_approval_rungs()
        .into_iter()
        .map(|rung| {
            burin_tui_util::localized_format!("  /approve {} — {}", rung.name, rung.summary)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub(super) fn approval_mode_help_text() -> String {
    burin_tui_util::localized_format!("Choose how much the agent asks you:\n{}\nYour choice is saved, so new sessions start there. Add `--session` to change this session only.\nTo allowlist one command pattern permanently: /permissions add --command 'git *' --action allow\n(use * as a wildcard; bare '*' alone matches everything for that matcher field)",
        approval_rung_lines())
}

pub(super) fn tool_approval_status_notice(rung: ApprovalRung, standing: ApprovalRung) -> String {
    burin_tui_util::localized_format!("Approvals: {} — {}\nNew sessions start in {}.\n{}\nAllowlist a command: /permissions add --command 'git *' --action allow\nList rules: /permissions list",
        rung.name,
        rung.summary,
        standing.name,
        approval_rung_lines())
}

pub(super) fn tool_approval_set_notice(rung: ApprovalRung, saved: bool) -> String {
    let scope = if saved {
        burin_tui_util::localization::translate(" Saved, so new sessions start here too.")
    } else {
        burin_tui_util::localization::translate(" This session only.")
    };
    burin_tui_util::localized_format!("Approvals: {} — {}{}", rung.name, rung.summary, scope)
}

/// A one-line description of the configured caps for the status notice.
pub(super) fn describe_limits(limits: SpendLimits) -> String {
    match (limits.max_cost_usd, limits.max_tokens) {
        (Some(c), Some(t)) => burin_tui_util::localized_format!("${c:.2} / {t} tok", c = c, t = t),
        (Some(c), None) => format!("${c:.2}"),
        (None, Some(t)) => burin_tui_util::localized_format!("{t} tok", t = t),
        (None, None) => burin_tui_util::localization::translate("no cap").to_string(),
    }
}

pub(super) fn usage_command_usage() -> String {
    burin_tui_util::localization::translate("Usage: /usage [current|today|7d|30d|all]. Historical usage reads <project>/.burin/usage.ndjson.")
        .to_string()
}

pub(super) fn usage_session_notice(app: &App) -> String {
    let usage = app.runtime.usage();
    let total_tokens = app.runtime.total_tokens();
    let cost = app.runtime.total_cost_usd();
    let at_least = app.runtime.spent().prefix();
    let limits = app.runtime.spend_limits();
    let session = app
        .session_id
        .as_deref()
        .unwrap_or(burin_tui_util::localization::translate("not started"));
    let mut lines = vec![
        burin_tui_util::localized_format!(
            "Usage for current session ({session}):",
            session = session
        ),
        burin_tui_util::localized_format!("  llm calls: {}", usage.llm_calls),
        burin_tui_util::localized_format!("  tool calls: {}", usage.tool_calls),
        burin_tui_util::localized_format!("  input tokens: {}", usage.input_tokens),
        burin_tui_util::localized_format!("  output tokens: {}", usage.output_tokens),
        burin_tui_util::localized_format!("  peak context: {}", usage.peak_context_tokens),
    ];
    lines.push(if let Some(cap) = limits.max_cost_usd {
        burin_tui_util::localized_format!(
            "  cost: {at_least}${cost:.4} / ${cap:.2}",
            at_least = at_least,
            cap = cap,
            cost = cost
        )
    } else {
        burin_tui_util::localized_format!(
            "  cost: {at_least}${cost:.4} / no cap",
            at_least = at_least,
            cost = cost
        )
    });
    lines.push(if let Some(cap) = limits.max_tokens {
        burin_tui_util::localized_format!(
            "  tokens: {total_tokens} / {cap}",
            cap = cap,
            total_tokens = total_tokens
        )
    } else {
        burin_tui_util::localized_format!(
            "  tokens: {total_tokens} / no cap",
            total_tokens = total_tokens
        )
    });
    lines.join("\n")
}

pub(super) fn run_usage_command(app: &App, args: &[String]) -> Result<String, String> {
    let action = args.first().map(|arg| arg.to_ascii_lowercase());
    match action.as_deref() {
        None => Ok(usage_session_notice(app)),
        Some("current" | "status") if args.len() == 1 => Ok(usage_session_notice(app)),
        Some("current" | "status") => Err(usage_command_usage()),
        Some("help" | "--help" | "-h") => Ok(usage_command_usage()),
        Some(window) if args.len() == 1 => {
            let window = UsageWindow::parse(window).ok_or_else(usage_command_usage)?;
            usage_window_notice(&app.project_root, window).map_err(|error| error.to_string())
        }
        Some(_) => Err(usage_command_usage()),
    }
}

/// `/notify [status|on|off|test]`: inspect or toggle the machine-global
/// turn-end / needs-input notification preferences, or fire a sample so the user
/// can verify their terminal / OS setup. Persists to the top-level
/// `notifications` key in `~/.burin/config.json` (the same file + shape the
/// macOS app reads).
pub(super) fn run_notify_command(app: &mut App, args: &[String]) -> Result<String, String> {
    if args.len() > 1 {
        return Err(notify_command_usage());
    }
    let action = args.first().map(|arg| arg.to_ascii_lowercase());
    match action.as_deref() {
        None | Some("status") => Ok(notify_status_notice(&app.notification_config)),
        Some(toggle @ ("on" | "off")) => {
            let enable = toggle == "on";
            let mutation =
                notification_config::update(|config| config.enabled = enable).map_err(|error| {
                    burin_tui_util::localized_format!(
                        "failed to save notification setting: {error}",
                        error = error
                    )
                })?;
            app.notification_config = mutation.config;
            Ok(burin_tui_util::localized_format!(
                "{} Saved to {}.",
                notify_status_notice(&app.notification_config),
                mutation.path.display()
            ))
        }
        Some("test") => {
            let channels = &app.notification_config.channels;
            if !channels.desktop && !channels.sound && !channels.bell {
                return Err(burin_tui_util::localization::translate(
                    "No notification channels are enabled — turn on desktop, sound, or bell first.",
                )
                .to_string());
            }
            let summary = notify_channels_summary(channels);
            let project = app.notification_project_name();
            // Ignores the enabled/focus/min-turn gates so the user can verify
            // their terminal / OS wiring even before flipping notifications on.
            crate::notify::notifier().fire_test(&app.notification_config, &project, "");
            Ok(burin_tui_util::localized_format!(
                "Sent a test notification through the configured channels ({summary}).",
                summary = summary
            ))
        }
        Some(_) => Err(notify_command_usage()),
    }
}

fn notify_status_notice(config: &NotificationConfig) -> String {
    if !config.enabled {
        return burin_tui_util::localization::translate(
            "Notifications: disabled. Enable with /notify on.",
        )
        .to_string();
    }
    let events = [
        ("turn-complete", config.events.turn_complete),
        ("needs-input", config.events.needs_input),
        ("failed", config.events.failed),
    ]
    .into_iter()
    .filter(|(_, on)| *on)
    .map(|(label, _)| label)
    .collect::<Vec<_>>();
    let events = if events.is_empty() {
        "none".to_string()
    } else {
        events.join(", ")
    };
    let focus = if config.only_when_unfocused {
        burin_tui_util::localization::translate("only when unfocused")
    } else {
        "always"
    };
    let min_turn = if config.min_turn_seconds > 0 {
        burin_tui_util::localized_format!(", min turn {}s", config.min_turn_seconds)
    } else {
        String::new()
    };
    burin_tui_util::localized_format!(
        "Notifications: enabled. Channels: {}. Events: {events}. Fires {focus}{min_turn}.",
        notify_channels_summary(&config.channels),
        events = events,
        focus = focus,
        min_turn = min_turn
    )
}

fn notify_channels_summary(channels: &NotificationChannels) -> String {
    let on = [
        ("desktop", channels.desktop),
        ("sound", channels.sound),
        ("bell", channels.bell),
    ]
    .into_iter()
    .filter(|(_, enabled)| *enabled)
    .map(|(label, _)| label)
    .collect::<Vec<_>>();
    if on.is_empty() {
        burin_tui_util::localization::translate("none").to_string()
    } else {
        on.join(", ")
    }
}

fn notify_command_usage() -> String {
    burin_tui_util::localization::translate(
        "Usage: /notify [status] | /notify on|off | /notify test",
    )
    .to_string()
}

fn usage_window_notice(project_root: &str, window: UsageWindow) -> anyhow::Result<String> {
    let path = project_usage_store_path(project_root);
    let records = read_records(&path)?;
    let rows = rollup_records(&records, window, current_epoch_ms());
    let mut lines = vec![
        burin_tui_util::localized_format!("Usage for {} by model:", window.label()),
        burin_tui_util::localized_format!("  store: {}", path.display()),
    ];
    if rows.is_empty() {
        lines.push(
            burin_tui_util::localization::translate("  no usage records in this window")
                .to_string(),
        );
        return Ok(lines.join("\n"));
    }
    let totals = usage_rollup_totals(&rows);
    lines.push(format_usage_rollup_row("total", &totals));
    for row in rows {
        lines.push(format_usage_rollup_row(&usage_rollup_label(&row), &row));
    }
    Ok(lines.join("\n"))
}

fn format_usage_rollup_row(label: &str, row: &UsageRollupRow) -> String {
    let cost = if let Some(complete_cost) = row.complete_cost_usd() {
        format!("${complete_cost:.4}")
    } else {
        burin_tui_util::localized_format!("at least ${:.4} ({} reported unpriced calls, {} reported calls with unknown usage, {} records without a complete cost)",
            row.known_cost_usd, row.unpriced_calls, row.usage_unknown_calls, row.unreported_cost_records)
    };
    let usage = if row.unreported_usage_records == 0 {
        "".to_string()
    } else {
        burin_tui_util::localized_format!(
            "at least ({} records without complete usage): ",
            row.unreported_usage_records
        )
    };
    burin_tui_util::localized_format!("  {label}: {} usage records, {usage}{} input / {} output tok, cache {} read / {} write, {cost}",
        row.records,
        row.input_tokens,
        row.output_tokens,
        row.cache_read_tokens,
        row.cache_write_tokens, cost = cost, label = label, usage = usage)
}

fn usage_rollup_label(row: &UsageRollupRow) -> String {
    if let Some(surface) = row.surface.as_deref().filter(|surface| !surface.is_empty()) {
        format!("{surface}/{}/{}", row.provider, row.model)
    } else {
        format!("{}/{}", row.provider, row.model)
    }
}

/// Params for harn's live `session/set_budget` control notification.
///
/// `/limit` replaces the prior client limit, so every live re-arm sends both
/// dimensions. A JSON null clears the dimension in harn's thread-local
/// `call_budget`; a number sets it. The session id is included for traceability
/// even though harn v0.8.60 only needs the frame on the engine thread.
///
/// Shared with the spend stop card's "Raise limit & continue" path
/// (`core::actions`), which re-arms the same way so a resubmit has live
/// headroom (burin#1561).
pub(crate) fn budget_rearm_params(session_id: &str, limits: SpendLimits) -> Value {
    serde_json::json!({
        "sessionId": session_id,
        "llm_cost_usd": limits.max_cost_usd,
        "llm_tokens": limits.max_tokens,
    })
}

pub(super) fn model_selector_arg(args: &[String]) -> Result<Option<&str>, String> {
    let Some(first) = args.first().map(String::as_str) else {
        return Ok(None);
    };
    match first {
        "list" | "picker" if args.len() == 1 => Ok(None),
        "use" | "select" if args.len() == 2 => args
            .get(1)
            .map(String::as_str)
            .filter(|selector| !selector.trim().is_empty())
            .map(Some)
            .ok_or_else(model_usage),
        "list" | "picker" | "use" | "select" => Err(model_usage()),
        "set" => {
            if args.len() == 2 {
                Ok(Some(args[1].as_str()))
            } else {
                Err(model_usage())
            }
        }
        selector if args.len() == 1 => Ok(Some(selector)),
        _ => Err(model_usage()),
    }
}

pub(super) fn model_usage() -> String {
    burin_tui_util::localization::translate("Usage: /model [list] | /model <selector> | /model use <selector> | /model effort <level|auto>.")
        .to_string()
}

pub(super) enum ToggleArg {
    Toggle,
    Set(bool),
    Status,
}

pub(super) fn parse_toggle_arg(command: &str, args: &[String]) -> Result<ToggleArg, String> {
    let Some(first) = args.first().map(|arg| arg.trim().to_ascii_lowercase()) else {
        return Ok(ToggleArg::Toggle);
    };
    if args.len() > 1 {
        return Err(burin_tui_util::localized_format!(
            "Usage: {command} [on|off|status].",
            command = command
        ));
    }
    match first.as_str() {
        "on" | "enable" | "enabled" | "true" => Ok(ToggleArg::Set(true)),
        "off" | "disable" | "disabled" | "false" => Ok(ToggleArg::Set(false)),
        "status" => Ok(ToggleArg::Status),
        _ => Err(burin_tui_util::localized_format!(
            "Usage: {command} [on|off|status].",
            command = command
        )),
    }
}

pub(super) fn enabled_word(enabled: bool) -> &'static str {
    if enabled {
        burin_tui_util::localization::translate("enabled")
    } else {
        burin_tui_util::localization::translate("disabled")
    }
}

/// True when `name` is a safe POSIX environment-variable name: a leading
/// letter or underscore followed by letters, digits, or underscores. Shared by
/// the `/keys --from-env` and `/mcp ... --client-secret-env` paths.
pub(super) fn env_var_name_is_safe(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first == '_' || first.is_ascii_alphabetic())
        && chars.all(|ch| ch == '_' || ch.is_ascii_alphanumeric())
}

#[cfg(test)]
mod limit_tests {
    use super::parse_limit_args;

    fn parse(text: &str) -> Option<(Option<f64>, Option<u64>)> {
        let limits = parse_limit_args(&[text.to_string()]).unwrap()?;
        Some((limits.max_cost_usd, limits.max_tokens))
    }

    #[test]
    fn zero_in_any_unit_clears_the_cap() {
        for zero in ["0", "0tok", "0k", "off"] {
            assert_eq!(parse(zero), Some((None, None)), "{zero}");
        }
        assert_eq!(parse("2k"), Some((None, Some(2000))));
    }
}
