//! Machine-global agent-behavior settings, shared by the TUI and the macOS IDE.
//!
//! These are user-facing PRODUCT settings, not
//! server feature flags. They persist under a TOP-LEVEL `agent` key in
//! `~/.burin/config.json` (a sibling of `tui` and `notifications`), because the
//! preference is machine-global rather than per-session. The macOS app reads the
//! same file and key shape (`Sources/BurinCore/Settings/AgentSettings.swift`), so
//! the schema here is the single source of truth: `camelCase` keys,
//! `#[serde(default)]` on every field, and lenient decoding of partial/unknown
//! JSON.
//!
//! CRITICAL: the Harn agent-loop runtime cannot read `~/.burin` (its sandbox
//! roots are project + pipeline only), so a pipeline that read the file directly
//! would silently drop the user's choice. The host resolves these settings HERE
//! (unsandboxed) and injects them into the loop through the
//! `runtime.pipeline_input` contract via [`agent_settings_pipeline_input_overlay`].

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const CONFIG_FILE: &str = "config.json";
const AGENT_KEY: &str = "agent";

/// The inference terminal wrap-up setting. When `enabled` (the default), a
/// non-natural terminal (budget/turn exhaustion, stuck, verify cap, forced
/// no-progress, pace cutoff) may narrate its own truthful closing message via one
/// tool-free, token-capped, short-timeout inference call over the run transcript,
/// instead of a hardcoded template. Any failure degrades silently to the
/// hardcoded floor, so it ships on; a user who wants the terse floor turns it off.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalWrapupConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
}

/// User-level rules. Another coding agent's personal file (`~/.codex/AGENTS.md`,
/// `~/.claude/CLAUDE.md`, ...) is written for that agent and loads only when
/// `include_other_agents` is set.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct UserRulesConfig {
    #[serde(default)]
    pub include_other_agents: bool,
}

/// Default per-session hard USD ceiling, armed when the user has not written
/// one. It exists to stop a runaway loop while it is still cheap, not to bound
/// normal work.
///
/// Sized from measured sessions rather than picked: across nine graded eval
/// cells the median session cost 0.073 USD, the ninetieth percentile 0.17, and
/// the most expensive 0.169. One dollar is about six times that maximum, which
/// leaves ordinary work untouched while still catching a loop early. A ceiling
/// an order of magnitude above the worst observed run is a backstop, not a
/// guardrail: it cannot fire until the money is already gone.
pub const DEFAULT_MAX_COST_USD: f64 = 1.0;

/// Which spend dimension actually decided the ceiling.
///
/// Cost and tokens are independent axes, and a receipt that names the wrong one
/// sends the operator to edit a setting that is not in force. `Both` is a real
/// state, not a fallback: bounding cost and context in one run is ordinary.
///
/// One type for both layers, because the question is the same on each; only the
/// spelling of the answer differs, which is why the names are two methods rather
/// than two enums that could drift apart on which dimensions exist.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpendDimensions {
    /// Only the USD dimension.
    Cost,
    /// Only the token dimension.
    Tokens,
    /// Both, so both names are actionable.
    Both,
}

impl SpendDimensions {
    /// Which dimensions decided, from whether each one did. `None` when neither
    /// did, in which case this layer decided nothing and defers to the next.
    pub fn from_decided(cost: bool, tokens: bool) -> Option<Self> {
        match (cost, tokens) {
            (true, true) => Some(Self::Both),
            (true, false) => Some(Self::Cost),
            (false, true) => Some(Self::Tokens),
            (false, false) => None,
        }
    }

    /// The process variable name(s) a person edits, in their words.
    pub fn environment_setting_name(self) -> &'static str {
        match self {
            Self::Cost => "BURIN_SPEND_LIMIT_USD",
            Self::Tokens => "BURIN_SPEND_LIMIT_TOKENS",
            Self::Both => "BURIN_SPEND_LIMIT_USD and BURIN_SPEND_LIMIT_TOKENS",
        }
    }

    /// The config key(s) a person edits, in their words.
    pub fn config_setting_name(self) -> &'static str {
        match self {
            Self::Cost => "agent.spendingLimits.maxCostUsd in ~/.burin/config.json",
            Self::Tokens => "agent.spendingLimits.maxTokens in ~/.burin/config.json",
            Self::Both => "agent.spendingLimits.maxCostUsd and .maxTokens in ~/.burin/config.json",
        }
    }
}

/// Which spelling of "no ceiling" the operator used.
///
/// Both spellings authorize the same absence, and they are edited in different
/// places, so the receipt has to say which one is in force.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpendOptOutOwner {
    /// `agent.spendingLimits.enabled: false` in the user's config.
    UserConfig,
    /// A spend variable set to `off` in the process environment, for this run.
    ProcessEnvironment(SpendDimensions),
}

impl SpendOptOutOwner {
    /// The setting a person edits to restore a ceiling, in their words.
    pub fn setting_name(self) -> &'static str {
        match self {
            Self::UserConfig => "agent.spendingLimits.enabled in ~/.burin/config.json",
            Self::ProcessEnvironment(dimensions) => dimensions.environment_setting_name(),
        }
    }
}

/// Which setting produced the ceiling in force.
///
/// The number alone cannot answer the question a person asks when a run stops,
/// which is "what do I change". It also cannot distinguish the two ways a
/// ceiling can be absent, and those two mean opposite things: nobody configured
/// one, or the operator turned it off on purpose. The first is a machine that
/// should be capped by the product default; the second is a stated choice that
/// must be honoured (bc#8376).
///
/// Every variant that came from a written setting carries WHICH dimension the
/// person wrote, not just which layer it came from. A label that names the layer
/// is not something a person can act on: pointing a token-only run at
/// `BURIN_SPEND_LIMIT_USD`, or a token-only config at `maxCostUsd`, is a wrong
/// answer rather than a vague one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SpendCeilingSource {
    /// `BURIN_SPEND_LIMIT_USD` and/or `BURIN_SPEND_LIMIT_TOKENS` in the process
    /// environment, which wins over everything persisted.
    ProcessEnvironment(SpendDimensions),
    /// `burin headless agent --max-spend-usd`, which wins over the process
    /// environment for this one run and, like it, cannot raise a stated
    /// ceiling.
    CommandLine,
    /// `agent.spendingLimits.maxCostUsd` and/or `.maxTokens` in the user's
    /// config.
    UserConfig(SpendDimensions),
    /// The product default from `spec/config-schema.json`, armed because the
    /// user set no value. This is the common case and it is still a ceiling.
    #[default]
    ProductDefault,
    /// A person raised the active session's ceiling from its stop card.
    SessionRaise,
    /// The operator asked for no ceiling, so there is none, on every surface.
    /// The payload says where they asked.
    OptedOut(SpendOptOutOwner),
}

impl SpendCeilingSource {
    /// The setting a person edits to change this ceiling, in their words.
    pub fn setting_name(self) -> &'static str {
        match self {
            Self::ProcessEnvironment(dimensions) => dimensions.environment_setting_name(),
            Self::CommandLine => "--max-spend-usd",
            Self::UserConfig(dimensions) => dimensions.config_setting_name(),
            Self::ProductDefault => {
                "the product default for agent.spendingLimits.maxCostUsd (no value set)"
            }
            Self::SessionRaise => "the raise-limit action in this session",
            Self::OptedOut(owner) => owner.setting_name(),
        }
    }

    /// Whether the operator explicitly asked to run with no ceiling.
    ///
    /// Distinct from [`BudgetConfig::is_unset`], which is also true for a
    /// configuration that simply produced no number. Only this one authorizes an
    /// unbounded run.
    pub fn is_opted_out(self) -> bool {
        matches!(self, Self::OptedOut(_))
    }
}

/// Machine-global default hard ceiling for each newly started agent session.
/// Harn remains the enforcement owner; clients only persist and project this
/// policy into Harn's typed session budget.
///
/// This is the PERSISTED shape, which is deliberately three-valued: a field is
/// absent (take the product default), present (take the written value), or
/// suppressed by `enabled: false` (no ceiling at all). Call
/// [`SpendingLimitsConfig::resolved`] to collapse it into the ceilings a surface
/// actually arms; never read the raw fields to decide what is in force, because
/// an absent `maxCostUsd` means the default is armed, not that nothing is.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpendingLimitsConfig {
    /// Whether any ceiling arms at all. Default true. Setting it false is the
    /// only way to run with no spend ceiling, and every surface reports that
    /// choice as an explicit absence rather than a number.
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_tokens: Option<u64>,
}

impl Default for SpendingLimitsConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            max_cost_usd: None,
            max_tokens: None,
        }
    }
}

/// The ceilings a surface arms, after defaults and the explicit opt-out are
/// applied. `None` here means "no ceiling in this dimension", and a surface that
/// records what it armed must record exactly this.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ResolvedSpendingLimits {
    pub max_cost_usd: Option<f64>,
    pub max_tokens: Option<u64>,
    /// Which persisted setting produced the values above.
    ///
    /// [`SpendCeilingSource::OptedOut`] is the one value that authorizes an
    /// unbounded run, and it is not derivable from the two fields: an opt-out
    /// and a configuration that produced no number are both `None, None`, and
    /// they must not be treated alike.
    pub source: SpendCeilingSource,
}

impl SpendingLimitsConfig {
    /// Collapse the persisted three-valued shape into the ceilings in force.
    /// An absent cost field takes the product default; `enabled: false` clears
    /// every dimension.
    pub fn resolved(self) -> ResolvedSpendingLimits {
        if !self.enabled {
            // NOT `default()`. The two look identical in the numbers and mean
            // opposite things, and the difference is what bc#8376 turned on: an
            // opted-out run is authorized to run unbounded, a run that merely
            // configured nothing is not.
            return ResolvedSpendingLimits {
                max_cost_usd: None,
                max_tokens: None,
                source: SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig),
            };
        }
        let normalized = self.normalized();
        ResolvedSpendingLimits {
            max_cost_usd: Some(normalized.max_cost_usd.unwrap_or(DEFAULT_MAX_COST_USD)),
            max_tokens: normalized.max_tokens,
            // Which dimension the person actually wrote, so a config that names
            // only `maxTokens` does not report `maxCostUsd` as the thing to
            // edit. The cost figure such a config runs under is the product
            // default, not anything they set.
            source: match SpendDimensions::from_decided(
                normalized.max_cost_usd.is_some(),
                normalized.max_tokens.is_some(),
            ) {
                Some(dimensions) => SpendCeilingSource::UserConfig(dimensions),
                None => SpendCeilingSource::ProductDefault,
            },
        }
    }

    pub fn normalized(self) -> Self {
        Self {
            enabled: self.enabled,
            max_cost_usd: self
                .max_cost_usd
                .filter(|value| value.is_finite() && *value > 0.0),
            max_tokens: self.max_tokens.filter(|value| *value > 0),
        }
    }
}

impl Default for TerminalWrapupConfig {
    fn default() -> Self {
        Self { enabled: true }
    }
}

/// The full `agent` config block. Every field has an explicit product default,
/// so an absent block is byte-identical to the product defaults.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct AgentConfig {
    #[serde(default)]
    pub terminal_wrapup: TerminalWrapupConfig,
    #[serde(default)]
    pub spending_limits: SpendingLimitsConfig,
    #[serde(default)]
    pub user_rules: UserRulesConfig,
}

impl AgentConfig {
    /// Whether the inference terminal wrap-up arms. Default ON.
    pub fn terminal_wrapup_enabled(&self) -> bool {
        self.terminal_wrapup.enabled
    }

    /// Whether other coding agents' personal rules files load. Default OFF.
    pub fn user_rules_include_other_agents(&self) -> bool {
        self.user_rules.include_other_agents
    }

    pub fn spending_limits(&self) -> SpendingLimitsConfig {
        self.spending_limits.normalized()
    }

    /// The ceilings this machine's settings actually arm. Every surface that
    /// installs or reports a spend ceiling reads THIS, not the raw block.
    pub fn resolved_spending_limits(&self) -> ResolvedSpendingLimits {
        self.spending_limits.resolved()
    }
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> AgentConfig {
    let Some(path) = config_path() else {
        return AgentConfig::default();
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> AgentConfig {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(raw) => raw,
        Err(_) => return AgentConfig::default(),
    };
    let parsed = match serde_json::from_str::<Value>(&raw) {
        Ok(value) => value,
        Err(_) => return AgentConfig::default(),
    };
    parsed
        .get(AGENT_KEY)
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

pub fn update(mutate: impl FnOnce(&mut AgentConfig)) -> Result<AgentConfig, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut AgentConfig),
) -> Result<AgentConfig, ConfigFileError> {
    config_file::update_subtree(path, &[AGENT_KEY], mutate)
}

/// The `runtime.pipeline_input` overlay carrying the host-resolved agent settings
/// the sandboxed pipeline cannot read for itself: `terminal_wrapup_enabled`
/// (`agent.terminalWrapup.enabled`) and
/// `user_rules_include_other_agents` (`agent.userRules.includeOtherAgents`). The host injects each resolved value
/// explicitly so the user's opt-out is honored and the applied value is
/// observable in the run.
pub fn agent_settings_pipeline_input_overlay(config: &AgentConfig) -> Map<String, Value> {
    let mut overlay = Map::new();
    overlay.insert(
        "terminal_wrapup_enabled".to_string(),
        Value::Bool(config.terminal_wrapup_enabled()),
    );
    overlay.insert(
        "user_rules_include_other_agents".to_string(),
        Value::Bool(config.user_rules_include_other_agents()),
    );
    overlay
}

fn default_true() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn default_config_enables_terminal_wrapup() {
        assert!(AgentConfig::default().terminal_wrapup_enabled());
    }

    #[test]
    fn absent_agent_block_defaults_on() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, json!({ "tui": { "session": {} } }).to_string()).unwrap();
        assert!(load_from_path(&path).terminal_wrapup_enabled());
    }

    #[test]
    fn missing_file_defaults_on() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("does-not-exist.json");
        assert_eq!(load_from_path(&path), AgentConfig::default());
        assert!(load_from_path(&path).terminal_wrapup_enabled());
    }

    #[test]
    fn malformed_file_defaults_on() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, "{ not json").unwrap();
        assert!(load_from_path(&path).terminal_wrapup_enabled());
    }

    #[test]
    fn explicit_opt_out_is_read_as_off() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            json!({ "agent": { "terminalWrapup": { "enabled": false } } }).to_string(),
        )
        .unwrap();
        assert!(!load_from_path(&path).terminal_wrapup_enabled());
    }

    #[test]
    fn unknown_keys_are_lenient() {
        let config: AgentConfig = serde_json::from_value(json!({
            "somethingFromTheFuture": 42,
            "terminalWrapup": { "enabled": false, "somethingElse": true }
        }))
        .unwrap();
        assert!(!config.terminal_wrapup_enabled());
    }

    #[test]
    fn overlay_injects_resolved_bool() {
        let mut config = AgentConfig::default();
        let on = agent_settings_pipeline_input_overlay(&config);
        assert_eq!(on["terminal_wrapup_enabled"], json!(true));
        assert_eq!(on["user_rules_include_other_agents"], json!(false));

        config.terminal_wrapup.enabled = false;
        let off = agent_settings_pipeline_input_overlay(&config);
        assert_eq!(off["terminal_wrapup_enabled"], json!(false));
    }

    #[test]
    fn camel_case_round_trip() {
        let config = AgentConfig {
            terminal_wrapup: TerminalWrapupConfig { enabled: false },
            spending_limits: SpendingLimitsConfig {
                enabled: true,
                max_cost_usd: Some(12.5),
                max_tokens: Some(50_000),
            },
            user_rules: UserRulesConfig {
                include_other_agents: true,
            },
        };
        let serialized = serde_json::to_value(&config).unwrap();
        assert_eq!(serialized["terminalWrapup"]["enabled"], json!(false));
        assert_eq!(serialized["userRules"]["includeOtherAgents"], json!(true));
        assert_eq!(serialized["spendingLimits"]["maxCostUsd"], json!(12.5));
        assert_eq!(serialized["spendingLimits"]["maxTokens"], json!(50_000));
        let restored: AgentConfig = serde_json::from_value(serialized).unwrap();
        assert_eq!(restored, config);
    }

    #[test]
    fn spending_limits_normalize_invalid_persisted_values() {
        let config: AgentConfig = serde_json::from_value(json!({
            "spendingLimits": { "maxCostUsd": -1.0, "maxTokens": 0 }
        }))
        .unwrap();
        assert_eq!(config.spending_limits(), SpendingLimitsConfig::default());
    }

    /// The load-bearing claim of bc#8376: a machine with NO `agent` block at all
    /// still arms a cost ceiling. This fails on the pre-fix code, where an
    /// absent `maxCostUsd` resolved to no ceiling.
    #[test]
    fn absent_settings_arm_the_default_cost_ceiling() {
        let resolved = AgentConfig::default().resolved_spending_limits();
        assert_eq!(resolved.max_cost_usd, Some(DEFAULT_MAX_COST_USD));
        assert_eq!(resolved.max_tokens, None);

        let empty_block: AgentConfig = serde_json::from_value(json!({})).unwrap();
        assert_eq!(
            empty_block.resolved_spending_limits().max_cost_usd,
            Some(DEFAULT_MAX_COST_USD)
        );
    }

    /// The Rust and Swift surfaces must arm the SAME number. `config-schema.json`
    /// is the registry both answer to, so pin the constant to the registry row
    /// rather than restating the value in two languages.
    #[test]
    fn the_default_ceiling_matches_the_shared_config_registry() {
        let declared = crate::config_schema::registry_default("agent.spendingLimits.maxCostUsd")
            .expect("the registry declares a default for the cost ceiling");
        assert_eq!(
            declared.as_f64(),
            Some(DEFAULT_MAX_COST_USD),
            "spec/config-schema.json and DEFAULT_MAX_COST_USD must agree"
        );
    }

    /// The negative control for the same claim: an explicit opt-out reports an
    /// absent ceiling, never a fabricated number.
    #[test]
    fn explicit_opt_out_resolves_to_no_ceiling_in_any_dimension() {
        let config: AgentConfig = serde_json::from_value(json!({
            "spendingLimits": { "enabled": false, "maxCostUsd": 12.5, "maxTokens": 500 }
        }))
        .unwrap();
        let resolved = config.resolved_spending_limits();
        assert_eq!(resolved.max_cost_usd, None);
        assert_eq!(resolved.max_tokens, None);
    }

    #[test]
    fn a_written_ceiling_wins_over_the_product_default() {
        let config: AgentConfig = serde_json::from_value(json!({
            "spendingLimits": { "maxCostUsd": 0.25 }
        }))
        .unwrap();
        assert_eq!(config.resolved_spending_limits().max_cost_usd, Some(0.25));
    }

    /// A persisted value that normalization rejects must fall back to the armed
    /// default, not to an uncapped session.
    #[test]
    fn an_invalid_written_ceiling_falls_back_to_the_default_not_to_no_ceiling() {
        let config: AgentConfig = serde_json::from_value(json!({
            "spendingLimits": { "maxCostUsd": -1.0 }
        }))
        .unwrap();
        assert_eq!(
            config.resolved_spending_limits().max_cost_usd,
            Some(DEFAULT_MAX_COST_USD)
        );
    }

    #[test]
    fn update_persists_limits_without_dropping_sibling_or_future_fields() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            json!({
                "tui": { "session": { "language": "fr" } },
                "agent": { "futurePolicy": { "enabled": true } }
            })
            .to_string(),
        )
        .unwrap();

        update_at_path(&path, |config| {
            config.spending_limits = SpendingLimitsConfig {
                enabled: true,
                max_cost_usd: Some(100.0),
                max_tokens: None,
            };
        })
        .unwrap();

        let root: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(root["agent"]["spendingLimits"]["maxCostUsd"], json!(100.0));
        assert_eq!(root["agent"]["futurePolicy"]["enabled"], json!(true));
        assert_eq!(root["tui"]["session"]["language"], json!("fr"));
    }
}

#[cfg(test)]
mod spend_ceiling_owner_tests {
    use super::*;

    /// The file the Mac app's settings row writes; its `AgentSettingsTests`
    /// holds the app to the same bytes.
    #[test]
    fn a_limit_saved_in_the_mac_app_applies_here() {
        let file: serde_json::Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Tests/Fixtures/config-spending-limit-from-mac.json"
        )))
        .expect("fixture parses");
        let config: AgentConfig =
            serde_json::from_value(file["agent"].clone()).expect("agent block parses");
        let resolved = config.resolved_spending_limits();
        assert_eq!(resolved.max_cost_usd, Some(2.5));
        assert_eq!(resolved.max_tokens, Some(500));
    }

    /// `spec/config-schema.json` owns the product default, and this holds the
    /// Rust literal to it.
    ///
    /// Two surfaces write this number: `DEFAULT_MAX_COST_USD` here and
    /// `AgentSettings.defaultMaxCostUsd` in Swift. They agreed by coincidence,
    /// with nothing keeping them together, so a change to either would have
    /// capped the terminal and the desktop app at different amounts with no
    /// test failing. The registry is the owner and each surface is pinned to it;
    /// the Swift half is `AgentSettingsTests`.
    #[test]
    fn the_registry_owns_the_default_spend_ceiling() {
        let registry = crate::config_schema::registry_default("agent.spendingLimits.maxCostUsd")
            .expect("the registry declares a default for the cost ceiling");
        let declared = registry.as_f64().expect("the declared default is a number");
        assert_eq!(
            declared, DEFAULT_MAX_COST_USD,
            "spec/config-schema.json and DEFAULT_MAX_COST_USD must be the same number"
        );
    }

    /// An absent block still arms the default. This is the claim in the issue's
    /// title, and it must not become vacuous if `resolved` is ever rewritten.
    #[test]
    fn a_machine_with_no_agent_block_is_still_capped() {
        let resolved = SpendingLimitsConfig::default().resolved();
        assert_eq!(resolved.max_cost_usd, Some(DEFAULT_MAX_COST_USD));
        assert_eq!(resolved.source, SpendCeilingSource::ProductDefault);
        assert!(!resolved.source.is_opted_out());
    }

    /// The two absences must not be confusable. Same numbers, opposite meaning:
    /// one authorizes an unbounded run and the other does not.
    #[test]
    fn an_opt_out_is_distinguishable_from_a_configuration_that_set_nothing() {
        let opted_out = SpendingLimitsConfig {
            enabled: false,
            max_cost_usd: None,
            max_tokens: None,
        }
        .resolved();
        assert_eq!(opted_out.max_cost_usd, None);
        assert_eq!(
            opted_out.source,
            SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig)
        );
        assert!(opted_out.source.is_opted_out());

        // The numbers alone cannot tell these apart, which is why the source
        // field exists rather than a derived predicate over the two Options.
        let never_configured = ResolvedSpendingLimits {
            max_cost_usd: None,
            max_tokens: None,
            source: SpendCeilingSource::ProductDefault,
        };
        assert_eq!(opted_out.max_cost_usd, never_configured.max_cost_usd);
        assert_eq!(opted_out.max_tokens, never_configured.max_tokens);
        assert_ne!(opted_out.source, never_configured.source);
        assert!(!never_configured.source.is_opted_out());
    }

    /// A written value is attributed to the user, not to the product default,
    /// so the receipt sends a reader to the file they actually edited.
    #[test]
    fn a_written_ceiling_is_attributed_to_the_user_config() {
        let resolved = SpendingLimitsConfig {
            enabled: true,
            max_cost_usd: Some(12.5),
            max_tokens: None,
        }
        .resolved();
        assert_eq!(resolved.max_cost_usd, Some(12.5));
        assert_eq!(
            resolved.source,
            SpendCeilingSource::UserConfig(SpendDimensions::Cost)
        );
        assert!(resolved.source.setting_name().contains("maxCostUsd"));
    }

    /// The config layer has the same failure the environment layer had: a
    /// person who wrote only `maxTokens` must not be sent to `maxCostUsd`.
    ///
    /// The falsifier is the absence assertion. While the source named the layer
    /// rather than the dimension, this config reported `maxCostUsd`, which is
    /// not a key they set, and the cost figure the run actually used was the
    /// product default rather than anything of theirs.
    #[test]
    fn a_token_only_config_names_the_token_key_and_not_the_cost_key() {
        let resolved = SpendingLimitsConfig {
            enabled: true,
            max_cost_usd: None,
            max_tokens: Some(50_000),
        }
        .resolved();
        assert_eq!(
            resolved.source,
            SpendCeilingSource::UserConfig(SpendDimensions::Tokens)
        );
        let named = resolved.source.setting_name();
        assert!(named.contains("maxTokens"), "got {named}");
        assert!(
            !named.contains("maxCostUsd"),
            "a token-only config must not point at the cost key; got {named}"
        );
        // The cost dimension still arms at the product default, which is the
        // reason naming the cost key here was wrong rather than merely vague.
        assert_eq!(resolved.max_cost_usd, Some(DEFAULT_MAX_COST_USD));
    }

    /// Both keys written names both, so the reader is not sent to one of two
    /// settings that are equally in force.
    #[test]
    fn a_config_written_in_both_dimensions_names_both_keys() {
        let resolved = SpendingLimitsConfig {
            enabled: true,
            max_cost_usd: Some(4.0),
            max_tokens: Some(50_000),
        }
        .resolved();
        assert_eq!(
            resolved.source,
            SpendCeilingSource::UserConfig(SpendDimensions::Both)
        );
        let named = resolved.source.setting_name();
        assert!(
            named.contains("maxCostUsd") && named.contains("maxTokens"),
            "got {named}"
        );
    }
}
