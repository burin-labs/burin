use std::path::Path;

use burin_tui_external_actions::{
    load_managed_policy, load_user_policy, update_user_policy, ApprovalMode, ManagedPolicy,
    UserPolicy,
};

pub(super) fn run(
    config_path: &Path,
    managed_path: &Path,
    args: &[String],
) -> Result<String, String> {
    if args.is_empty() || matches!(args.first().map(String::as_str), Some("status" | "show")) {
        return render(
            &load_user_policy(config_path)?,
            load_managed_policy(managed_path)?.as_ref(),
        );
    }
    let [setting, value] = args else {
        return Err(usage());
    };
    validate_setting(setting, value)?;
    let policy = update_user_policy(config_path, |policy| match setting.as_str() {
        "approval" => {
            policy.approval_mode = match value.as_str() {
                "ask" => ApprovalMode::Ask,
                "auto" | "adversarial-auto" | "adversarial_auto" => ApprovalMode::AdversarialAuto,
                _ => policy.approval_mode,
            }
        }
        "live" => {
            policy.live_actions_enabled = parse_switch(value).unwrap_or(policy.live_actions_enabled)
        }
        "biometric" => {
            policy.require_biometric_for_live =
                parse_switch(value).unwrap_or(policy.require_biometric_for_live)
        }
        "test-limit" => {
            if let Some(amount) = parse_money_limit(value) {
                policy.test_auto_limit_minor = amount;
            }
        }
        "live-limit" => {
            if let Some(amount) = parse_money_limit(value) {
                policy.live_auto_limit_minor = amount;
            }
        }
        _ => {}
    })?;
    let mut rendered = render(&policy, load_managed_policy(managed_path)?.as_ref())?;
    rendered.push_str(&burin_tui_util::localized_format!(
        "\nSaved to {}.",
        config_path.display()
    ));
    Ok(rendered)
}

fn validate_setting(setting: &str, value: &str) -> Result<(), String> {
    let valid = match setting {
        "approval" => matches!(
            value,
            "ask" | "auto" | "adversarial-auto" | "adversarial_auto"
        ),
        "live" | "biometric" => parse_switch(value).is_some(),
        "test-limit" | "live-limit" => parse_money_limit(value).is_some(),
        _ => false,
    };
    valid.then_some(()).ok_or_else(usage)
}

fn parse_switch(value: &str) -> Option<bool> {
    match value {
        "on" | "enable" | "enabled" => Some(true),
        "off" | "disable" | "disabled" => Some(false),
        _ => None,
    }
}

fn parse_money_limit(value: &str) -> Option<i64> {
    let value = value.trim().trim_start_matches('$');
    if value == "off" {
        return Some(0);
    }
    let (whole, fraction) = value.split_once('.').unwrap_or((value, ""));
    if whole.is_empty()
        || !whole.bytes().all(|byte| byte.is_ascii_digit())
        || fraction.len() > 2
        || !fraction.bytes().all(|byte| byte.is_ascii_digit())
    {
        return None;
    }
    let dollars = whole.parse::<i64>().ok()?;
    let cents = match fraction.len() {
        0 => 0,
        1 => fraction.parse::<i64>().ok()?.checked_mul(10)?,
        _ => fraction.parse::<i64>().ok()?,
    };
    dollars.checked_mul(100)?.checked_add(cents)
}

fn usage() -> String {
    burin_tui_util::localization::translate("Usage: /safety [status | approval ask|auto | live on|off | biometric on|off | test-limit $N|off | live-limit $N|off]").to_string()
}

fn render(user: &UserPolicy, managed: Option<&ManagedPolicy>) -> Result<String, String> {
    let approval = match user.approval_mode {
        ApprovalMode::Ask => burin_tui_util::localization::translate("ask every time"),
        ApprovalMode::AdversarialAuto => {
            burin_tui_util::localization::translate("automatic after independent safety review")
        }
    };
    let mut lines = vec![
        burin_tui_util::localization::translate("External-action safety:").to_string(),
        burin_tui_util::localized_format!("- Approval: {approval}", approval = approval),
        burin_tui_util::localized_format!(
            "- Live actions: {}",
            crate::commands::util::enabled_word(user.live_actions_enabled)
        ),
        burin_tui_util::localized_format!(
            "- Biometric check for live actions: {}",
            if user.require_biometric_for_live {
                burin_tui_util::localization::translate("required")
            } else {
                burin_tui_util::localization::translate("optional")
            }
        ),
        burin_tui_util::localized_format!(
            "- Test auto limit: {} {}",
            format_minor(user.test_auto_limit_minor),
            user.currency
        ),
        burin_tui_util::localized_format!(
            "- Live auto limit: {} {}",
            format_minor(user.live_auto_limit_minor),
            user.currency
        ),
    ];
    if let Some(managed) = managed {
        let name = managed
            .policy_id
            .as_deref()
            .unwrap_or(burin_tui_util::localization::translate(
                "local managed policy",
            ));
        lines.push(burin_tui_util::localized_format!(
            "- Organization policy: {name} (can only tighten these choices)",
            name = name
        ));
        if managed.disable_external_actions {
            lines.push(
                burin_tui_util::localization::translate("  - All outside actions are blocked.")
                    .to_string(),
            );
        }
        if managed.forbid_auto_approval {
            lines.push(
                burin_tui_util::localization::translate("  - Automatic approval is blocked.")
                    .to_string(),
            );
        }
        if managed.forbid_live_actions {
            lines.push(
                burin_tui_util::localization::translate("  - Live actions are blocked.")
                    .to_string(),
            );
        }
        if managed.require_biometric_for_live {
            lines.push(
                burin_tui_util::localization::translate(
                    "  - Biometric confirmation is required for live actions.",
                )
                .to_string(),
            );
        }
        if let Some(limit) = managed.max_test_spend_minor {
            lines.push(burin_tui_util::localized_format!(
                "  - Test ceiling: {} {}",
                format_minor(limit.max(0)),
                managed.currency.as_deref().unwrap_or(&user.currency)
            ));
        }
        if let Some(limit) = managed.max_live_spend_minor {
            lines.push(burin_tui_util::localized_format!(
                "  - Live ceiling: {} {}",
                format_minor(limit.max(0)),
                managed.currency.as_deref().unwrap_or(&user.currency)
            ));
        }
    } else {
        lines.push(
            burin_tui_util::localization::translate("- Organization policy: none").to_string(),
        );
    }
    lines.push(
        burin_tui_util::localization::translate(
            "Test mode cannot spend money or create real travel. Live actions stay off by default.",
        )
        .to_string(),
    );
    Ok(lines.join("\n"))
}

pub(super) fn format_minor(amount: i64) -> String {
    let sign = if amount < 0 { "-" } else { "" };
    let absolute = amount.unsigned_abs();
    format!("{sign}{}.{:02}", absolute / 100, absolute % 100)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn money_limits_parse_without_floating_point_rounding() {
        assert_eq!(parse_money_limit("$523.40"), Some(52_340));
        assert_eq!(parse_money_limit("12.3"), Some(1_230));
        assert_eq!(parse_money_limit("off"), Some(0));
        assert_eq!(parse_money_limit("12.345"), None);
    }

    #[test]
    fn safety_update_preserves_unrelated_config_and_reports_managed_envelope() {
        let dir = tempfile::tempdir().expect("tempdir");
        let config = dir.path().join("config.json");
        let managed = dir.path().join("managed-policy.json");
        std::fs::write(&config, r#"{"theme":"dark"}"#).expect("seed config");
        std::fs::write(
            &managed,
            r#"{"externalActions":{"forbidAutoApproval":true,"policyId":"team-safe"}}"#,
        )
        .expect("seed managed policy");
        let rendered = run(
            &config,
            &managed,
            &["approval".to_string(), "auto".to_string()],
        )
        .expect("update safety");
        let root: Value =
            serde_json::from_str(&std::fs::read_to_string(config).expect("read config"))
                .expect("parse config");
        assert_eq!(root["theme"], "dark");
        assert_eq!(root["externalActions"]["approvalMode"], "adversarial_auto");
        assert!(rendered.contains("team-safe (can only tighten these choices)"));
    }
}
