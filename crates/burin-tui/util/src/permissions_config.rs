//! Machine-global permission settings, shared by the TUI and the macOS IDE.
//!
//! Persisted under a top-level `permissions` key in `~/.burin/config.json`, a
//! sibling of `agent`, `tui`, and `notifications`, following
//! [`crate::agent_config`]'s contract exactly: `camelCase` keys,
//! `#[serde(default)]` on every field, lenient decoding of partial and unknown
//! JSON, and an absent block byte-identical to the shipped default.
//!
//! The macOS app mirrors this schema the way `AgentSettings.swift` mirrors
//! `AgentConfig`. One schema, two readers, no third.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::paths;

const CONFIG_FILE: &str = "config.json";
const PERMISSIONS_KEY: &str = "permissions";

/// How far a wildcard `allow` rule is honored.
///
/// **The variant order is load-bearing.** `Ord` is derived from declaration
/// order, most restrictive first, so a future enterprise or workspace-admin
/// ceiling is `min(user, admin)` and nothing else. A boolean could express "the
/// admin forced it off" but not "the admin set a ceiling and the user may
/// choose anything at or below it", and widening a security setting's domain
/// after it ships means reinterpreting values users already wrote.
///
/// `Never` exists because a two-value domain would collapse the ceiling and the
/// default into one value. `Always` exists because it is today's behavior, and
/// a setting whose domain cannot express the status quo silently removes the
/// user's ability to keep it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WildcardRuleLevel {
    /// Wildcard `allow` rules are dropped in every workspace.
    Never,
    /// Wildcard `allow` rules survive only in a trusted workspace.
    #[default]
    TrustedOnly,
    /// Wildcard `allow` rules survive wherever they are written.
    Always,
}

impl WildcardRuleLevel {
    /// The wire spelling, for `permissions list` and any other report of the
    /// effective value.
    pub fn as_str(self) -> &'static str {
        match self {
            WildcardRuleLevel::Never => "never",
            WildcardRuleLevel::TrustedOnly => "trustedOnly",
            WildcardRuleLevel::Always => "always",
        }
    }
}

/// The full `permissions` config block. Every field defaults to its shipped
/// value so an absent block is byte-identical to the product defaults.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionsConfig {
    /// Read through [`PermissionsConfig::wildcard_rules`], which also reports an
    /// unusable configured value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wildcard_rules: Option<WildcardRuleLevelSetting>,
    /// Whether a linked Git worktree records trust from its trusted main checkout.
    /// A malformed value fails closed rather than silently enabling inheritance.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inherit_worktree_trust: Option<Value>,
}

/// A configured wildcard-rule level, including a value that is not a level.
///
/// Decoding straight into [`WildcardRuleLevel`] would make a typo fail the
/// whole `permissions` subtree, which the loader then treats as absent. Keeping
/// the raw value lets callers run the safe default while reporting the exact
/// value that could not be used.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum WildcardRuleLevelSetting {
    Known(WildcardRuleLevel),
    Unknown(Value),
}

impl PermissionsConfig {
    pub fn inherit_worktree_trust(&self) -> bool {
        match self.inherit_worktree_trust.as_ref() {
            None => true,
            Some(value) => value.as_bool().unwrap_or(false),
        }
    }
    /// The effective level, plus the offending value when one was configured.
    /// Callers that initialize a user-facing surface must report that value.
    pub fn wildcard_rules(&self) -> (WildcardRuleLevel, Option<String>) {
        match self.wildcard_rules.as_ref() {
            None => (WildcardRuleLevel::default(), None),
            Some(WildcardRuleLevelSetting::Known(level)) => (*level, None),
            Some(WildcardRuleLevelSetting::Unknown(value)) => {
                let rendered = match value {
                    Value::String(text) => text.clone(),
                    other => other.to_string(),
                };
                (WildcardRuleLevel::default(), Some(rendered))
            }
        }
    }
}

/// The effective wildcard level for this machine.
///
/// Consumers call this and never read the config key directly, so the day an
/// admin source exists it is one function body that changes rather than every
/// call site. bc#6493 is the counterexample: a shadowed private `burin_home()`
/// meant the fix had to be hunted for instead of made once.
pub fn wildcard_rule_policy() -> WildcardRuleLevel {
    load().wildcard_rules().0
}

pub fn inherit_worktree_trust() -> bool {
    load().inherit_worktree_trust()
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> PermissionsConfig {
    let Some(path) = config_path() else {
        return PermissionsConfig::default();
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> PermissionsConfig {
    let Ok(raw) = burin_tui_durable_file::read_to_string(path) else {
        return PermissionsConfig::default();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return PermissionsConfig::default();
    };
    parsed
        .get(PERMISSIONS_KEY)
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn write(contents: Value) -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, contents.to_string()).unwrap();
        (dir, path)
    }

    /// The clamp is `min(user, admin)`, which is only meaningful if the domain
    /// is ordered. Pinning the order here so a future variant cannot be
    /// inserted in the wrong place without failing a test.
    #[test]
    fn the_levels_are_ordered_most_restrictive_first() {
        assert!(WildcardRuleLevel::Never < WildcardRuleLevel::TrustedOnly);
        assert!(WildcardRuleLevel::TrustedOnly < WildcardRuleLevel::Always);
        assert_eq!(
            WildcardRuleLevel::Never.min(WildcardRuleLevel::Always),
            WildcardRuleLevel::Never,
            "an admin ceiling of `never` must win over a user asking for `always`"
        );
    }

    #[test]
    fn the_default_is_trusted_only() {
        assert_eq!(
            PermissionsConfig::default().wildcard_rules(),
            (WildcardRuleLevel::TrustedOnly, None)
        );
    }

    #[test]
    fn worktree_trust_inheritance_defaults_on_and_invalid_values_fail_closed() {
        assert!(PermissionsConfig::default().inherit_worktree_trust());
        let (_dir, path) = write(json!({ "permissions": { "inheritWorktreeTrust": false } }));
        assert!(!load_from_path(&path).inherit_worktree_trust());
        let (_dir, path) = write(json!({ "permissions": { "inheritWorktreeTrust": "true" } }));
        assert!(!load_from_path(&path).inherit_worktree_trust());
    }

    #[test]
    fn an_absent_block_is_the_default() {
        let (_dir, path) = write(json!({ "tui": { "session": {} } }));
        assert_eq!(load_from_path(&path), PermissionsConfig::default());
    }

    #[test]
    fn a_missing_file_is_the_default() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("does-not-exist.json");
        assert_eq!(load_from_path(&path), PermissionsConfig::default());
    }

    #[test]
    fn a_malformed_file_is_the_default() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, "{ not json").unwrap();
        assert_eq!(load_from_path(&path), PermissionsConfig::default());
    }

    #[test]
    fn each_level_round_trips_through_its_wire_spelling() {
        for (wire, level) in [
            ("never", WildcardRuleLevel::Never),
            ("trustedOnly", WildcardRuleLevel::TrustedOnly),
            ("always", WildcardRuleLevel::Always),
        ] {
            let (_dir, path) = write(json!({ "permissions": { "wildcardRules": wire } }));
            assert_eq!(
                load_from_path(&path).wildcard_rules(),
                (level, None),
                "{wire}"
            );
            assert_eq!(level.as_str(), wire);
        }
    }

    /// The falsifier for the silent-default trap: an unusable value has to come
    /// back WITH the value, or the caller cannot distinguish it from absence.
    #[test]
    fn an_unrecognized_level_is_reported_with_the_safe_default() {
        let (_dir, path) = write(json!({ "permissions": { "wildcardRules": "alway" } }));
        assert_eq!(
            load_from_path(&path).wildcard_rules(),
            (WildcardRuleLevel::TrustedOnly, Some("alway".to_string()))
        );

        let (_dir, path) = write(json!({ "permissions": { "wildcardRules": 3 } }));
        assert_eq!(
            load_from_path(&path).wildcard_rules(),
            (WildcardRuleLevel::TrustedOnly, Some("3".to_string()))
        );
    }

    /// A typo must not widen the effective policy either. `wildcard_rule_policy`
    /// is the seam every consumer calls, and it cannot report the offending
    /// value, so the one thing it owes is resolving to the safe default.
    #[test]
    fn wildcard_rule_policy_resolves_an_unrecognized_level_to_the_default() {
        let (_dir, path) = write(json!({ "permissions": { "wildcardRules": "alway" } }));
        assert_eq!(
            load_from_path(&path).wildcard_rules().0,
            WildcardRuleLevel::TrustedOnly
        );
    }

    /// Keeping the unknown value must not fail the whole permissions subtree.
    #[test]
    fn an_unrecognized_level_does_not_discard_other_permissions_settings() {
        let (_dir, path) = write(json!({
            "permissions": { "wildcardRules": "alway", "somethingFuture": 3 }
        }));
        let config = load_from_path(&path);
        assert!(matches!(
            config.wildcard_rules,
            Some(WildcardRuleLevelSetting::Unknown(Value::String(ref value))) if value == "alway"
        ));
        assert_eq!(
            config.wildcard_rules(),
            (WildcardRuleLevel::TrustedOnly, Some("alway".to_string()))
        );
    }

    /// The setting is a sibling, not an owner. Reading it must not depend on
    /// what else the shared config file happens to hold.
    #[test]
    fn other_surfaces_blocks_are_ignored_rather_than_fatal() {
        let (_dir, path) = write(json!({
            "agent": { "terminalWrapup": { "enabled": false } },
            "permissions": { "wildcardRules": "never", "somethingFuture": 3 },
            "notifications": { "sound": "ping" },
        }));
        assert_eq!(
            load_from_path(&path).wildcard_rules(),
            (WildcardRuleLevel::Never, None)
        );
    }
}
