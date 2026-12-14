//! `/context` argument handling and the user-facing context-window report.
//!
//! The protocol layer validates Harn's checkpoint once into
//! [`ContextTokenBreakdown`]. This module only applies presentation policy:
//! catalog-owned limits, plain labels by default, and protocol detail behind
//! `--verbose`.

use burin_tui_state::{ContextTokenBreakdown, ContextTokenSegment, CONTEXT_TOKEN_BREAKDOWN_SCHEMA};

use crate::context_headroom::context_limit_tokens;
use crate::core::App;

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
enum ContextAction {
    Status { verbose: bool },
    Refresh,
    Help,
}

fn parse_context_args(args: &[String]) -> Result<ContextAction, String> {
    let tokens = args
        .iter()
        .map(|arg| arg.trim().to_ascii_lowercase())
        .filter(|arg| !arg.is_empty())
        .collect::<Vec<_>>();
    if let [only] = tokens.as_slice() {
        match only.as_str() {
            "help" | "--help" | "-h" => return Ok(ContextAction::Help),
            "refresh" | "reload" => return Ok(ContextAction::Refresh),
            _ => {}
        }
    }
    let mut verbose = false;
    let mut saw_status = false;
    for token in &tokens {
        match token.as_str() {
            "--verbose" | "-v" | "verbose" if !verbose => verbose = true,
            "status" | "current" if !saw_status => saw_status = true,
            _ => return Err(context_command_usage()),
        }
    }
    Ok(ContextAction::Status { verbose })
}

fn context_command_usage() -> String {
    let usage = burin_tui_commands::lookup("/context")
        .map(|command| (*command).usage())
        .unwrap_or_else(|| "/context [status|refresh|--verbose]".to_string());
    burin_tui_util::localized_format!("Usage: {usage}. Shows how much of the model's context window the latest request used, broken down by segment, plus the workspace guidance loaded for this session. Add --verbose for per-segment ids and assembly counts; refresh re-runs the project context readiness check.", usage = usage)
}

/// Handle the locally answerable `/context` forms.
///
/// `None` deliberately delegates `refresh` and the no-receipt fallback to
/// Harn's existing context-readiness pipeline.
pub(super) fn run_context_command(app: &App, args: &[String]) -> Option<Result<String, String>> {
    match parse_context_args(args) {
        Err(usage) => Some(Err(usage)),
        Ok(ContextAction::Help) => Some(Ok(context_command_usage())),
        Ok(ContextAction::Refresh) => None,
        Ok(ContextAction::Status { verbose }) => app
            .runtime
            .context_token_breakdown()
            .map(|breakdown| Ok(context_breakdown_notice(breakdown, app, verbose)))
            .or_else(|| {
                app.runtime
                    .guidance_resolution()
                    .map(|_| Ok(guidance_lines(app).join("\n")))
            }),
    }
}

fn context_breakdown_notice(breakdown: &ContextTokenBreakdown, app: &App, verbose: bool) -> String {
    let provider = fallback(&breakdown.provider, "unknown-provider");
    let model = fallback(&breakdown.model, "unknown-model");
    let call_id = fallback(&breakdown.call_id, "unknown-call");
    let tool_format = fallback(&breakdown.tool_format, "unknown");
    let usage = app.runtime.usage();
    let limit = context_limit_tokens(
        &app.project_root,
        &app.host_session_controls.selected_model(),
        breakdown,
    );

    let mut lines = vec![
        burin_tui_util::localization::translate("Context for latest request").to_string(),
        burin_tui_util::localized_format!(
            "  model: {model} via {provider}",
            model = model,
            provider = provider
        ),
        context_headroom_line(breakdown.context_tokens, limit, model),
        burin_tui_util::localized_format!(
            "  made up of: {} input + {} reserved for the reply",
            format_tokens(breakdown.input_tokens),
            format_tokens(breakdown.output_budget_tokens),
        ),
        burin_tui_util::localized_format!(
            "  session cache: {} read / {} write tokens",
            format_tokens(usage.cache_read_tokens),
            format_tokens(usage.cache_write_tokens),
        ),
    ];
    if app.runtime.guidance_resolution().is_some() {
        lines.push(String::new());
        lines.extend(guidance_lines(app));
    }
    if verbose {
        lines.push(burin_tui_util::localized_format!(
            "  call: {call_id} (iteration {})",
            breakdown.iteration,
            call_id = call_id
        ));
        lines.push(burin_tui_util::localized_format!(
            "  assembled: {} messages, {} native tool schemas, {} provider tools",
            format_tokens(breakdown.message_count),
            format_tokens(breakdown.native_tool_count),
            format_tokens(breakdown.provider_tool_count),
        ));
        lines.push(burin_tui_util::localized_format!(
            "  reported by: {CONTEXT_TOKEN_BREAKDOWN_SCHEMA} (tool format: {tool_format})",
            CONTEXT_TOKEN_BREAKDOWN_SCHEMA = CONTEXT_TOKEN_BREAKDOWN_SCHEMA,
            tool_format = tool_format
        ));
    }

    let mut segments = breakdown
        .segments
        .iter()
        .filter(|segment| !segment.label.trim().is_empty() || !segment.id.trim().is_empty())
        .collect::<Vec<_>>();
    if segments.is_empty() {
        lines.push(String::new());
        lines.push(
            burin_tui_util::localization::translate("  no segment details reported").to_string(),
        );
        return lines.join("\n");
    }
    segments.sort_by(|left, right| {
        right
            .tokens
            .cmp(&left.tokens)
            .then_with(|| segment_label(left).cmp(segment_label(right)))
    });
    let segment_total = segments
        .iter()
        .fold(0_u64, |total, segment| total.saturating_add(segment.tokens));

    if segment_total != breakdown.context_tokens {
        lines.push(burin_tui_util::localized_format!(
            "  note: segments add up to {}, not the reported total of {}.",
            format_tokens(segment_total),
            format_tokens(breakdown.context_tokens),
        ));
    } else if verbose {
        lines.push(burin_tui_util::localized_format!(
            "  segments add up to {}, matching the reported total.",
            format_tokens(segment_total),
        ));
    }
    if verbose {
        lines.push(
            burin_tui_util::localization::translate("  counted by Harn when the request was assembled; the provider's own count can differ \
             slightly, and cached tokens still occupy the window.")
                .to_string(),
        );
    }

    lines.push(String::new());
    if verbose {
        lines.push(format!(
            "{:<28} {:<22} {:>12} {:>8} {:>9}",
            "Segment",
            "Id",
            "Tokens",
            "Share",
            burin_tui_util::localization::translate("Of limit")
        ));
    } else {
        lines.push(format!("{:<28} {:>12} {:>8}", "Segment", "Tokens", "Share"));
    }
    for segment in segments {
        if verbose {
            lines.push(format!(
                "{:<28} {:<22} {:>12} {:>8} {:>9}",
                clamp_to(segment_label(segment), 28),
                clamp_to(fallback(&segment.id, "-"), 22),
                format_tokens(segment.tokens),
                format_share(segment.tokens, breakdown.context_tokens),
                limit
                    .map(|limit| format_share(segment.tokens, limit))
                    .unwrap_or_else(|| "-".to_string()),
            ));
        } else {
            lines.push(format!(
                "{:<28} {:>12} {:>8}",
                clamp_to(segment_label(segment), 28),
                format_tokens(segment.tokens),
                format_share(segment.tokens, breakdown.context_tokens),
            ));
        }
    }
    lines.join("\n")
}

fn guidance_lines(app: &App) -> Vec<String> {
    let Some(resolution) = app.runtime.guidance_resolution() else {
        return Vec::new();
    };
    let mut lines = vec![burin_tui_util::localized_format!(
        "Workspace guidance: {} loaded, {} omitted",
        resolution.delivered_count(),
        resolution.omitted_count()
    )];
    for file in &resolution.guidance_files {
        let state = if !file.delivered {
            "omitted"
        } else if file.truncated {
            burin_tui_util::localization::translate("partly loaded")
        } else {
            "loaded"
        };
        lines.push(format!("  {} ({}, {})", file.path, file.scope, state));
    }
    lines
}

fn context_headroom_line(used: u64, limit: Option<u64>, model: &str) -> String {
    match limit {
        Some(limit) => {
            let over = if used > limit {
                burin_tui_util::localization::translate(", which is over the declared limit")
            } else {
                ""
            };
            burin_tui_util::localized_format!(
                "  in use: {} of {} tokens ({} of the context limit){over}",
                format_tokens(used),
                format_tokens(limit),
                format_share(used, limit),
                over = over
            )
        }
        None => burin_tui_util::localized_format!(
            "  in use: {} tokens (no context limit declared for {model})",
            format_tokens(used),
            model = model
        ),
    }
}

fn segment_label(segment: &ContextTokenSegment) -> &str {
    let label = segment.label.trim();
    if label.is_empty() {
        segment.id.trim()
    } else {
        label
    }
}

fn fallback<'a>(value: &'a str, default: &'a str) -> &'a str {
    let value = value.trim();
    if value.is_empty() {
        default
    } else {
        value
    }
}

fn format_tokens(tokens: u64) -> String {
    let reversed = tokens.to_string().chars().rev().collect::<Vec<_>>();
    let mut grouped = String::new();
    for (index, ch) in reversed.into_iter().enumerate() {
        if index > 0 && index % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(ch);
    }
    grouped.chars().rev().collect()
}

fn format_share(tokens: u64, total: u64) -> String {
    if total == 0 {
        return "-".to_string();
    }
    format!("{:.1}%", (tokens as f64 / total as f64) * 100.0)
}

fn clamp_to(text: &str, max: usize) -> String {
    let mut chars = text.chars().collect::<Vec<_>>();
    if chars.len() <= max {
        return text.to_string();
    }
    chars.truncate(max.saturating_sub(1));
    format!("{}…", chars.into_iter().collect::<String>())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(raw: &[&str]) -> Vec<String> {
        raw.iter().map(|arg| (*arg).to_string()).collect()
    }

    #[test]
    fn every_documented_context_action_is_handled() {
        let usage = burin_tui_commands::lookup("/context")
            .map(|command| (*command).usage())
            .expect("/context is in the slash-command catalog");
        let documented = usage
            .split_once('[')
            .and_then(|(_, rest)| rest.split_once(']'))
            .map(|(inner, _)| inner)
            .expect("catalog usage documents actions in [a|b|c] form")
            .split('|')
            .map(str::trim)
            .filter(|action| !action.is_empty())
            .collect::<Vec<_>>();
        assert!(
            documented.len() >= 3,
            "incomplete catalog usage: {documented:?}"
        );
        for action in documented {
            assert!(
                parse_context_args(&args(&[action])).is_ok(),
                "/context {action} is documented but rejected"
            );
        }
    }

    #[test]
    fn context_args_parse_to_their_documented_meaning() {
        for raw in [vec![], vec!["status"]] {
            assert_eq!(
                parse_context_args(&args(&raw)),
                Ok(ContextAction::Status { verbose: false })
            );
        }
        for raw in [
            vec!["--verbose"],
            vec!["-v"],
            vec!["status", "--verbose"],
            vec!["--verbose", "status"],
            vec!["Status", "--VERBOSE"],
        ] {
            assert_eq!(
                parse_context_args(&args(&raw)),
                Ok(ContextAction::Status { verbose: true })
            );
        }
        assert_eq!(
            parse_context_args(&args(&["refresh"])),
            Ok(ContextAction::Refresh)
        );
        assert_eq!(
            parse_context_args(&args(&["help"])),
            Ok(ContextAction::Help)
        );
    }

    #[test]
    fn unrecognized_context_args_are_rejected_rather_than_forwarded() {
        for bad in [
            vec!["--verbse"],
            vec!["profiles"],
            vec!["status", "extra"],
            vec!["--verbose", "--verbose"],
            vec!["refresh", "--verbose"],
            vec!["help", "status"],
        ] {
            assert!(
                parse_context_args(&args(&bad)).is_err(),
                "/context {bad:?} should be a usage error"
            );
        }
    }

    #[test]
    fn headroom_reports_share_or_names_the_missing_limit() {
        let known = context_headroom_line(50_000, Some(200_000), "gpt-4o-mini");
        assert!(known.contains("50,000 of 200,000 tokens"), "{known}");
        assert!(known.contains("25.0%"), "{known}");

        let unknown = context_headroom_line(50_000, None, "some-local-model");
        assert!(unknown.contains("no context limit declared for some-local-model"));
        assert!(
            !unknown.contains('%'),
            "must not invent a percentage: {unknown}"
        );

        let over = context_headroom_line(210_000, Some(200_000), "gpt-4o-mini");
        assert!(over.contains("105.0%"), "{over}");
        assert!(over.contains("over the declared limit"), "{over}");
    }
}
