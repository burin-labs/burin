//! `spec/config-schema.json` lists every key in `~/.burin/config.json`; the
//! help center's settings-file page is generated from it. These tests hold the
//! Rust typed views of the file to that registry: every block this crate
//! serializes must produce exactly the leaf paths the registry lists, with each
//! optional field populated so `skip_serializing_if` cannot hide one.
//!
//! Falsifier: add a field to any of these structs, or a row to the registry,
//! without the other, and the matching test fails naming the path.

use std::collections::BTreeSet;

use burin_tui_util::agent_config::{
    AgentConfig, SpendingLimitsConfig, TerminalWrapupConfig, UserRulesConfig,
};
use burin_tui_util::config_schema::{leaf_paths, registry_leaf_paths};
use burin_tui_util::connected_services::{ConnectedService, ConnectedServicesConfig};
use burin_tui_util::lane_config::LaneConfig;
use burin_tui_util::model_selection_config::{ModelSelectionConfig, ModelSelectionPreference};
use burin_tui_util::notification_config::NotificationConfig;
use burin_tui_util::permissions_config::{
    PermissionsConfig, WildcardRuleLevel, WildcardRuleLevelSetting,
};
use burin_tui_util::session_config::{
    MidTurnDelivery, MidTurnDeliverySetting, SandboxProfileSetting, SessionConfig,
};
use burin_tui_util::session_title_config::SessionTitleConfig;
use burin_tui_util::signals_config::{QuietHours, SignalsConfig};
use serde::Serialize;

fn assert_block_matches<T: Serialize>(block: &str, prefix: &str, value: &T) {
    let serialized = serde_json::to_value(value).expect("config serializes");
    let code = leaf_paths(prefix, &serialized);
    let registry: BTreeSet<String> = registry_leaf_paths(block)
        .into_iter()
        .filter(|path| path == prefix || path.starts_with(&format!("{prefix}.")))
        .collect();
    let missing_rows: Vec<_> = code.difference(&registry).collect();
    let stale_rows: Vec<_> = registry.difference(&code).collect();
    assert!(
        missing_rows.is_empty() && stale_rows.is_empty(),
        "{block}: code writes keys the registry lacks {missing_rows:?}; \
         registry lists keys the code never writes {stale_rows:?}. \
         Update spec/config-schema.json and run pnpm run codegen:config-reference."
    );
}

#[test]
fn privacy_block_matches_the_registry() {
    assert_block_matches(
        "privacy",
        "privacy",
        &burin_tui_util::privacy_profile::PrivacyProfile::default(),
    );
}

#[test]
fn agent_block_matches_the_registry() {
    assert_block_matches(
        "agent",
        "agent",
        &AgentConfig {
            terminal_wrapup: TerminalWrapupConfig { enabled: true },
            spending_limits: SpendingLimitsConfig {
                enabled: true,
                max_cost_usd: Some(1.0),
                max_tokens: Some(1),
            },
            user_rules: UserRulesConfig {
                include_other_agents: true,
            },
        },
    );
}

#[test]
fn lane_block_matches_the_registry() {
    assert_block_matches(
        "lane",
        "lane",
        &LaneConfig {
            offboard_recipient: Some("peer".to_string()),
            ..LaneConfig::default()
        },
    );
}

#[test]
fn model_selection_block_matches_the_registry() {
    assert_block_matches(
        "modelSelection",
        "modelSelection",
        &ModelSelectionConfig {
            provider: "openai".to_string(),
            model_id: "gpt".to_string(),
            preference: ModelSelectionPreference::User,
            reasoning_effort: Some("high".to_string()),
        },
    );
}

#[test]
fn notifications_block_matches_the_registry() {
    assert_block_matches(
        "notifications",
        "notifications",
        &NotificationConfig::default(),
    );
}

#[test]
fn permissions_block_matches_the_registry() {
    assert_block_matches(
        "permissions",
        "permissions",
        &PermissionsConfig {
            wildcard_rules: Some(WildcardRuleLevelSetting::Known(WildcardRuleLevel::Always)),
            inherit_worktree_trust: Some(serde_json::Value::Bool(true)),
        },
    );
}

#[test]
fn signals_block_matches_the_registry() {
    assert_block_matches(
        "signals",
        "signals",
        &SignalsConfig {
            quiet_hours: QuietHours {
                start: Some("22:00".to_string()),
                end: Some("07:00".to_string()),
            },
            ..SignalsConfig::default()
        },
    );
}

#[test]
fn session_titles_block_matches_the_registry() {
    assert_block_matches(
        "sessionTitles",
        "sessionTitles",
        &SessionTitleConfig::default(),
    );
}

#[test]
fn connected_services_block_matches_the_registry() {
    assert_block_matches(
        "connectedServices",
        "connectedServices",
        &ConnectedServicesConfig {
            enabled: vec![ConnectedService::parse("duffel").expect("valid id")],
            disabled: vec![],
        },
    );
}

#[test]
fn tui_session_subtree_matches_the_registry() {
    assert_block_matches(
        "tui",
        "tui.session",
        &SessionConfig {
            conversation_language: Some("fr".to_string()),
            security_mode: Some("strict".to_string()),
            guard_model: Some("guard".to_string()),
            git_checkpoint: Some(true),
            mid_turn_delivery: Some(MidTurnDeliverySetting::Known(MidTurnDelivery::Steer)),
            sandbox_profile: Some(SandboxProfileSetting::Text("unrestricted".to_string())),
            approval_rung: Some(serde_json::Value::String("auto-review".to_string())),
        },
    );
}

/// The bare `tui.*` leaves are written by single-key persisters in the render
/// and util crates rather than a struct; each persister's own tests assert its
/// row exists. This side asserts the registry lists nothing else at that level,
/// so a row cannot be added for a key no code writes.
#[test]
fn tui_block_has_only_the_session_subtree_and_the_known_bare_leaves() {
    let bare: BTreeSet<String> = registry_leaf_paths("tui")
        .into_iter()
        .filter(|path| !path.starts_with("tui.session."))
        .collect();
    let expected: BTreeSet<String> = [
        "tui.accessibilityMode",
        "tui.mouse",
        "tui.statusLine",
        "tui.transcriptDensity",
    ]
    .into_iter()
    .map(str::to_string)
    .collect();
    assert_eq!(bare, expected);
}
