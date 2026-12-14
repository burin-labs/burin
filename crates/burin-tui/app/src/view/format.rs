//! Pure label and duration formatting shared across the view's overlays and
//! chrome. No `Frame`, no rendering — just `state` → display string mappings,
//! kept here so every panel speaks the same vocabulary.

use std::time::{Duration, SystemTime};

use burin_tui_state::{AgentMode, AgentStatus, MessageRole};
use burin_tui_util::text::first_line;

pub(super) fn role_label(role: MessageRole) -> &'static str {
    match role {
        MessageRole::User => burin_tui_util::localization::translate("user"),
        MessageRole::Assistant => burin_tui_util::localization::translate("assistant"),
        MessageRole::System => burin_tui_util::localization::translate("system"),
    }
}

pub(super) fn one_line_preview(text: &str) -> String {
    let preview = first_line(text);
    const MAX_LEN: usize = 54;
    if preview.chars().count() <= MAX_LEN {
        return preview.to_string();
    }
    let mut truncated = preview.chars().take(MAX_LEN - 1).collect::<String>();
    truncated.push('…');
    truncated
}

pub(super) fn age_label(ts: SystemTime) -> String {
    match ts.elapsed() {
        Ok(age) => format_duration_short(age),
        Err(_) => burin_tui_util::localization::translate("future").to_string(),
    }
}

pub(super) fn format_duration_short(duration: Duration) -> String {
    let seconds = duration.as_secs();
    if seconds < 1 {
        "now".to_string()
    } else if seconds < 60 {
        format!("{seconds}s")
    } else if seconds < 3_600 {
        format!("{}m", seconds / 60)
    } else if seconds < 86_400 {
        format!("{}h", seconds / 3_600)
    } else {
        format!("{}d", seconds / 86_400)
    }
}

pub(super) fn format_duration_ms(duration_ms: u64) -> String {
    if duration_ms < 1_000 {
        burin_tui_util::localized_format!("{duration_ms}ms", duration_ms = duration_ms)
    } else if duration_ms < 59_950 {
        // 59_950ms and up would print `60.0s`.
        format!("{:.1}s", duration_ms as f64 / 1_000.0)
    } else {
        format!("{:.1}m", duration_ms as f64 / 60_000.0)
    }
}

pub(super) fn option_u64(value: Option<u64>) -> String {
    value
        .map(|number| number.to_string())
        .unwrap_or_else(|| "none".to_string())
}

pub(super) fn bool_word(value: bool) -> &'static str {
    if value {
        burin_tui_util::localization::translate("on")
    } else {
        burin_tui_util::localization::translate("off")
    }
}

pub(super) fn env_state(name: &str) -> &'static str {
    match std::env::var_os(name) {
        Some(value) if !value.is_empty() => "set",
        _ => "unset",
    }
}

pub(super) fn status_word(status: AgentStatus) -> &'static str {
    match status {
        AgentStatus::Idle => burin_tui_util::localization::translate("idle"),
        AgentStatus::Running => burin_tui_util::localization::translate("running"),
        AgentStatus::AwaitingApproval => burin_tui_util::localization::translate("awaiting input"),
    }
}

pub(super) fn mode_label(mode: AgentMode) -> &'static str {
    mode.as_str()
}

#[cfg(test)]
mod tests {
    use super::format_duration_ms;

    #[test]
    fn duration_promotes_before_printing_sixty_seconds() {
        assert_eq!(format_duration_ms(59_949), "59.9s");
        assert_eq!(format_duration_ms(59_960), "1.0m");
    }
}
