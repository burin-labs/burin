//! Shared session runtime settings for the Rust TUI and headless engine.
//!
//! These are host-side mirrors of Harn runtime knobs that already exist in the
//! pipelines. Commands persist them under `tui.session` in `~/.burin/config.json`
//! and both regular/headless startup apply them before spawning the in-process
//! Harn engine.

use std::path::{Path, PathBuf};

use burin_tui_protocol::PromptDelivery;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value};

use crate::config_file::{self, ConfigFileError};
use crate::paths;

pub const DEFAULT_GUARD_MODEL: &str = "deberta-v3-prompt-injection-v2";

const CONFIG_FILE: &str = "config.json";
const TUI_KEY: &str = "tui";
const SESSION_KEY: &str = "session";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConversationLanguage {
    pub code: &'static str,
    pub prompt_name: &'static str,
    pub display_name: &'static str,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_language: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub security_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guard_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_checkpoint: Option<bool>,
    /// What happens to a message submitted while a turn is running.
    ///
    /// Absent means [`MidTurnDelivery::Steer`], the behavior every build before
    /// this setting had, so an untouched config keeps its current feel. Read
    /// through [`SessionConfig::mid_turn_delivery`], which also reports a value
    /// that is not one of the three.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mid_turn_delivery: Option<MidTurnDeliverySetting>,
    /// OS confinement profile: `worktree` (default) or `unrestricted`.
    ///
    /// Kept as a raw setting so every invalid JSON shape survives config
    /// decoding and the engine can reject it at the typed run boundary.
    /// Turning confinement off is an operator decision and is never inferred
    /// from an ambient environment variable.
    #[serde(
        default,
        deserialize_with = "deserialize_optional_sandbox_profile",
        skip_serializing_if = "Option::is_none"
    )]
    pub sandbox_profile: Option<SandboxProfileSetting>,
    /// The approval rung new sessions start in, as a canonical ladder name.
    ///
    /// Absent means the interactive default. Stored as a raw JSON value for
    /// the same reason `sandbox_profile` is: the compatibility loader treats
    /// an undecodable `tui.session` subtree as absent, so decoding straight
    /// into a typed rung would let one typo here silently discard every other
    /// session setting. Read it through
    /// [`SessionConfig::standing_approval_rung`], which also reports a value
    /// that is not a rung instead of quietly substituting the default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval_rung: Option<Value>,
}

/// A configured sandbox profile, including a value of the wrong JSON type.
///
/// Decoding directly into `String` would make one malformed value discard the
/// complete `tui.session` subtree because the compatibility loader treats an
/// undecodable subtree as absent. Retaining the raw value lets the engine fail
/// loudly without losing unrelated settings or rewriting the user's value.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SandboxProfileSetting {
    Text(String),
    Unknown(Value),
}

impl SandboxProfileSetting {
    pub fn text(&self) -> Option<&str> {
        match self {
            Self::Text(value) => Some(value),
            Self::Unknown(_) => None,
        }
    }

    /// A safe diagnostic label. The configured value itself may contain
    /// accidentally pasted sensitive material and must not reach UI or logs.
    pub fn value_kind(&self) -> &'static str {
        match self {
            Self::Text(_) => "string",
            Self::Unknown(Value::Null) => "null",
            Self::Unknown(Value::Bool(_)) => "boolean",
            Self::Unknown(Value::Number(_)) => "number",
            Self::Unknown(Value::String(_)) => "string",
            Self::Unknown(Value::Array(_)) => "array",
            Self::Unknown(Value::Object(_)) => "object",
        }
    }
}

/// Preserve JSON `null` as an invalid configured value. Serde's normal
/// `Option<T>` decoder turns both a missing field and an explicit null into
/// `None`, which would make a malformed security setting indistinguishable
/// from the confined default.
fn deserialize_optional_sandbox_profile<'de, D>(
    deserializer: D,
) -> Result<Option<SandboxProfileSetting>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Value::deserialize(deserializer)?;
    Ok(Some(match value {
        Value::String(value) => SandboxProfileSetting::Text(value),
        value => SandboxProfileSetting::Unknown(value),
    }))
}

/// What the TUI does with a prompt submitted while a turn is still running.
///
/// These are the three things a person can mean by typing mid-turn. Each one
/// reaches Harn as an ACP delivery prompt; [`MidTurnDelivery::plan`] says which.
///
/// The wire values are exactly `steer`, `interrupt`, and `queue`. There are no
/// aliases: one spelling per behavior keeps the config answerable by reading
/// this enum rather than a parser.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MidTurnDelivery {
    /// Redirect the running turn at its next tool/iteration boundary.
    #[default]
    Steer,
    /// Stop the running turn and start from this message now.
    Interrupt,
    /// Start a new turn with it once this one ends.
    Queue,
}

/// A configured delivery mode, including one that is not a delivery mode.
///
/// Decoding straight into [`MidTurnDelivery`] would make a single typo fail the
/// whole `tui.session` subtree, and the loader treats a failed subtree as
/// absent — so one bad character would silently discard every other session
/// setting. Keeping the unknown value instead lets the session start with the
/// default AND say out loud what it could not use.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum MidTurnDeliverySetting {
    Known(MidTurnDelivery),
    Unknown(serde_json::Value),
}

/// What a mid-turn message sends: one delivery prompt, and for "deliver now"
/// a `session/cancel` after it. A pending steer survives the cancel and opens
/// the next turn, which is how Harn spells "interrupt with this message".
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MidTurnPlan {
    pub delivery: PromptDelivery,
    pub cancel_running_turn: bool,
}

impl MidTurnDelivery {
    pub fn plan(self) -> MidTurnPlan {
        let (delivery, cancel_running_turn) = match self {
            Self::Steer => (PromptDelivery::Steer, false),
            Self::Interrupt => (PromptDelivery::Steer, true),
            Self::Queue => (PromptDelivery::Queue, false),
        };
        MidTurnPlan {
            delivery,
            cancel_running_turn,
        }
    }

    /// The configured spelling, for diagnostics that report what is in force.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Steer => "steer",
            Self::Interrupt => "interrupt",
            Self::Queue => "queue",
        }
    }
}

impl SessionConfig {
    pub fn language(&self) -> Option<ConversationLanguage> {
        self.conversation_language
            .as_deref()
            .and_then(parse_conversation_language)
            .flatten()
    }

    pub fn normalized_security_mode(&self) -> Option<&'static str> {
        self.security_mode
            .as_deref()
            .and_then(parse_security_mode)
            .flatten()
    }

    pub fn normalized_guard_model(&self) -> Option<String> {
        let value = non_empty_owned(self.guard_model.as_deref())?;
        match normalize_token(&value).as_str() {
            "clear" | "default" | "harn-default" => None,
            _ => Some(value),
        }
    }

    /// On unless the user turned it off. A safety net that has to be switched
    /// on is absent exactly when it is needed: the undo point for a turn has to
    /// exist before the turn runs, and nobody enables it before their first bad
    /// turn. Checkpoints are cheap (a tree in a private object store, capped by
    /// retention) and invisible to other Git clients, so defaulting them on
    /// costs a snapshot per prompt and buys an undo for every agent edit.
    pub fn git_checkpoint_enabled(&self) -> bool {
        self.git_checkpoint.unwrap_or(true)
    }

    /// The configured standing approval rung as written, or `None` when the
    /// key is absent.
    ///
    /// Deliberately not resolved here. `burin-tui-permissions` owns the rung
    /// ladder and depends on this crate, so resolution lives there; this
    /// accessor only reports what the file holds. `Err` carries a safe
    /// rendering of a value that is not a string, so a caller can say what it
    /// could not use rather than silently starting in the default.
    pub fn standing_approval_rung_text(&self) -> Option<Result<&str, String>> {
        self.approval_rung.as_ref().map(|value| match value {
            Value::String(text) => Ok(text.as_str()),
            other => Err(other.to_string()),
        })
    }

    /// The configured mid-turn delivery, plus the offending value when the key
    /// held something that is not one of the three modes.
    ///
    /// The caller is expected to surface that value. A stop/steer policy that
    /// silently reverts to the default is exactly the kind of setting a user
    /// believes is in force while it is not.
    pub fn mid_turn_delivery(&self) -> (MidTurnDelivery, Option<String>) {
        match self.mid_turn_delivery.as_ref() {
            None => (MidTurnDelivery::default(), None),
            Some(MidTurnDeliverySetting::Known(mode)) => (*mode, None),
            Some(MidTurnDeliverySetting::Unknown(value)) => {
                let rendered = match value {
                    serde_json::Value::String(text) => text.clone(),
                    other => other.to_string(),
                };
                (MidTurnDelivery::default(), Some(rendered))
            }
        }
    }
}

pub struct ConfigMutation {
    pub config: SessionConfig,
    pub path: PathBuf,
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> SessionConfig {
    let Some(path) = config_path() else {
        return SessionConfig::default();
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> SessionConfig {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(raw) => raw,
        Err(_) => return SessionConfig::default(),
    };
    let parsed = match serde_json::from_str::<Value>(&raw) {
        Ok(value) => value,
        Err(_) => return SessionConfig::default(),
    };
    parsed
        .get(TUI_KEY)
        .and_then(|tui| tui.get(SESSION_KEY))
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

pub fn update(mutate: impl FnOnce(&mut SessionConfig)) -> Result<ConfigMutation, ConfigFileError> {
    let path = config_path().ok_or_else(unresolved_config_path_error)?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut SessionConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let config = config_file::update_subtree(path, &[TUI_KEY, SESSION_KEY], mutate)?;
    Ok(ConfigMutation {
        config,
        path: path.to_path_buf(),
    })
}

pub fn persist_at_path(path: &Path, config: &SessionConfig) -> Result<(), ConfigFileError> {
    config_file::update_subtree(path, &[TUI_KEY, SESSION_KEY], |current| {
        *current = config.clone();
    })
    .map(|_| ())
}

fn unresolved_config_path_error() -> ConfigFileError {
    config_file::missing_path_error("could not resolve ~/.burin/config.json")
}

pub fn pipeline_input_overlay(config: &SessionConfig) -> Map<String, Value> {
    let mut overlay = Map::new();
    if let Some(policy) = security_policy_overlay(config) {
        overlay.insert("security_policy".to_string(), Value::Object(policy));
    }
    // Deliver feature flags host-side (bc#4282): resolve the ~/.burin cache +
    // overlay here, where the filesystem is reachable, and carry the merged
    // variant map so the sandboxed agent loop reads flags from pipeline_input
    // instead of a denied ~/.burin read.
    crate::feature_flags::inject_feature_flag_variants(&mut overlay);
    // Same reason, same seam: the pipelines root is a host fact, resolved
    // where the filesystem is reachable and carried in, so the confined run
    // never derives it from a hard-coded project-relative path (bc#8963).
    crate::paths::inject_pipelines_root(&mut overlay);
    overlay
}

pub fn merge_pipeline_input_overlays(
    mut base: Map<String, Value>,
    overlay: Map<String, Value>,
) -> Map<String, Value> {
    for (key, value) in overlay {
        match (base.get_mut(&key), value) {
            (Some(Value::Object(existing)), Value::Object(next)) => {
                let merged = merge_pipeline_input_overlays(std::mem::take(existing), next);
                *existing = merged;
                if key == "security_policy" {
                    drop_non_local_guard_model(existing);
                }
            }
            (_, next) => {
                base.insert(key, next);
            }
        }
    }
    base
}

fn security_policy_overlay(config: &SessionConfig) -> Option<Map<String, Value>> {
    let mode = config.normalized_security_mode();
    let guard_model = config.normalized_guard_model();
    if mode.is_none() && guard_model.is_none() {
        return None;
    }

    let mut policy = Map::new();
    policy.insert(
        "mode".to_string(),
        Value::String(mode.unwrap_or("local-ml").to_string()),
    );
    if policy.get("mode").and_then(Value::as_str) == Some("local-ml") {
        policy.insert(
            "guard_model".to_string(),
            Value::String(guard_model.unwrap_or_else(|| DEFAULT_GUARD_MODEL.to_string())),
        );
    }
    Some(policy)
}

fn drop_non_local_guard_model(policy: &mut Map<String, Value>) {
    if policy.get("mode").and_then(Value::as_str) != Some("local-ml") {
        policy.remove("guard_model");
    }
}

pub fn set_conversation_language(raw: &str) -> Result<ConfigMutation, String> {
    let language = parse_conversation_language(raw)
        .ok_or_else(language_usage)?
        .map(|language| language.code.to_string());
    let mutation = update(|config| {
        config.conversation_language = language.clone();
    })
    .map_err(|error| format!("failed to save language preference: {error}"))?;
    Ok(mutation)
}

pub fn conversation_language_status(config: &SessionConfig) -> String {
    match config.language() {
        Some(language) => localized_format!(
            "Conversation language: {} ({}).",
            language.display_name,
            language.code
        ),
        None => {
            crate::localization::translate("Conversation language: default English.").to_string()
        }
    }
}

pub fn run_guard_config_command(args: &[String]) -> Result<String, String> {
    let action = args.first().map(String::as_str).unwrap_or("status");
    match action {
        "status" | "inspect" => Ok(guard_status(&load())),
        "mode" => {
            let raw = args.get(1).map(String::as_str).ok_or_else(guard_usage)?;
            let mode = parse_security_mode(raw)
                .ok_or_else(guard_usage)?
                .ok_or_else(guard_usage)?;
            let mutation = update(|config| {
                config.security_mode = Some(mode.to_string());
            })
            .map_err(|error| format!("failed to save guard mode: {error}"))?;
            Ok(format!(
                "{} Saved to {}.",
                guard_status(&mutation.config),
                mutation.path.display()
            ))
        }
        "model" => {
            let raw = args.get(1).map(String::as_str).ok_or_else(guard_usage)?;
            let normalized = normalize_token(raw);
            let next_model = match normalized.as_str() {
                "clear" | "default" | "harn-default" => None,
                _ => Some(raw.trim().to_string()),
            };
            if next_model.as_deref().is_some_and(str::is_empty) {
                return Err(guard_usage());
            }
            let mutation = update(|config| {
                config.security_mode = Some("local-ml".to_string());
                config.guard_model = next_model.clone();
            })
            .map_err(|error| format!("failed to save guard model: {error}"))?;
            Ok(format!(
                "{} Saved to {}.",
                guard_status(&mutation.config),
                mutation.path.display()
            ))
        }
        "off" | "disable" => {
            let mutation = update(|config| {
                config.security_mode = Some("off".to_string());
            })
            .map_err(|error| format!("failed to save guard mode: {error}"))?;
            Ok(format!(
                "{} Saved to {}.",
                guard_status(&mutation.config),
                mutation.path.display()
            ))
        }
        _ => Err(guard_usage()),
    }
}

pub fn guard_status(config: &SessionConfig) -> String {
    let mode = config
        .normalized_security_mode()
        .map(ToString::to_string)
        .unwrap_or_else(|| crate::localization::translate("runtime default").to_string());
    let model = config
        .normalized_guard_model()
        .unwrap_or_else(|| DEFAULT_GUARD_MODEL.to_string());
    if mode == "local-ml" {
        return localized_format!(
            "Guard: mode {mode}, model {model}.",
            mode = mode,
            model = model
        );
    }
    localized_format!(
        "Guard: mode {mode}, model {model} saved for {saved_mode}.",
        mode = mode,
        model = model,
        saved_mode = "local-ml"
    )
}

/// Save the approval rung new sessions start in.
///
/// Takes a canonical ladder name the caller has already resolved. Writing an
/// unresolved word here would put a spelling in the file that the next startup
/// cannot read back, which is the failure this setting exists to avoid.
pub fn set_standing_approval_rung(canonical_name: &str) -> Result<ConfigMutation, String> {
    let name = canonical_name.to_string();
    update(|config| config.approval_rung = Some(Value::String(name)))
        .map_err(|error| format!("failed to save the approval setting: {error}"))
}

pub fn set_git_checkpoint_enabled(enabled: bool) -> Result<ConfigMutation, String> {
    let mutation = update(|config| set_git_checkpoint_state(config, enabled))
        .map_err(|error| format!("failed to save checkpoint setting: {error}"))?;
    Ok(mutation)
}

fn set_git_checkpoint_state(config: &mut SessionConfig, enabled: bool) {
    config.git_checkpoint = Some(enabled);
}

pub fn git_checkpoint_status(config: &SessionConfig) -> String {
    let state = if config.git_checkpoint_enabled() {
        crate::localization::translate("enabled")
    } else {
        crate::localization::translate("disabled")
    };
    localized_format!("Git checkpoint safety net: {state}.", state = state)
}

pub fn parse_conversation_language(raw: &str) -> Option<Option<ConversationLanguage>> {
    let normalized = normalize_token(raw);
    if normalized.is_empty() {
        return None;
    }
    if matches!(
        normalized.as_str(),
        "system" | "default" | "english" | "en" | "off" | "clear"
    ) {
        return Some(None);
    }
    let language = match normalized.as_str() {
        "french" | "fr" => ConversationLanguage {
            code: "fr",
            prompt_name: "French",
            display_name: "French",
        },
        "spanish" | "es" => ConversationLanguage {
            code: "es",
            prompt_name: "Spanish",
            display_name: "Spanish",
        },
        "german" | "de" => ConversationLanguage {
            code: "de",
            prompt_name: "German",
            display_name: "German",
        },
        "italian" | "it" => ConversationLanguage {
            code: "it",
            prompt_name: "Italian",
            display_name: "Italian",
        },
        "portuguese" | "pt" => ConversationLanguage {
            code: "pt",
            prompt_name: "Portuguese",
            display_name: "Portuguese",
        },
        "japanese" | "ja" => ConversationLanguage {
            code: "ja",
            prompt_name: "Japanese",
            display_name: "Japanese",
        },
        "korean" | "ko" => ConversationLanguage {
            code: "ko",
            prompt_name: "Korean",
            display_name: "Korean",
        },
        "russian" | "ru" => ConversationLanguage {
            code: "ru",
            prompt_name: "Russian",
            display_name: "Russian",
        },
        "simplifiedchinese" | "simplified-chinese" | "zh-hans" | "zh_cn" | "zh-cn" | "zh"
        | "chinese" => ConversationLanguage {
            code: "zh-Hans",
            prompt_name: "Simplified Chinese",
            display_name: "Simplified Chinese",
        },
        "traditionalchinese"
        | "traditional-chinese"
        | "zh-hant"
        | "zh_tw"
        | "zh-tw"
        | "zh_hk"
        | "zh-hk" => ConversationLanguage {
            code: "zh-Hant",
            prompt_name: "Traditional Chinese",
            display_name: "Traditional Chinese",
        },
        _ => return None,
    };
    Some(Some(language))
}

pub fn parse_security_mode(raw: &str) -> Option<Option<&'static str>> {
    match normalize_token(raw).as_str() {
        "" | "status" | "inspect" | "show" => None,
        "default" | "runtime-default" | "clear" => Some(None),
        "spotlight" => Some(Some("spotlight")),
        "strict" => Some(Some("strict")),
        "local-ml" | "localml" | "local" | "ml" => Some(Some("local-ml")),
        "off" | "false" | "no" | "0" | "disable" | "disabled" => Some(Some("off")),
        _ => None,
    }
}

pub fn language_usage() -> String {
    localized_format!(
        "Usage: {}",
        "/language <system|en|fr|es|de|it|pt|ja|ko|ru|zh-Hans|zh-Hant>"
    )
}

pub fn guard_usage() -> String {
    "Usage: /guard [status] | /guard mode <spotlight|strict|local-ml|off> | \
     /guard model <catalog-id|default|clear> | /guard list|install|remove|verify ..."
        .to_string()
}

fn normalize_token(raw: &str) -> String {
    raw.trim().to_ascii_lowercase().replace([' ', '_'], "-")
}

fn non_empty_owned(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToString::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The three wire spellings decode, and nothing else does. No aliases: a
    /// second spelling for one behavior is a second thing to keep in sync.
    #[test]
    fn mid_turn_delivery_decodes_exactly_the_three_documented_spellings() {
        for (wire, expected) in [
            ("steer", MidTurnDelivery::Steer),
            ("interrupt", MidTurnDelivery::Interrupt),
            ("queue", MidTurnDelivery::Queue),
        ] {
            let config: SessionConfig =
                serde_json::from_value(json!({ "midTurnDelivery": wire })).unwrap();
            assert_eq!(config.mid_turn_delivery(), (expected, None), "wire {wire}");
        }

        let aliased: SessionConfig =
            serde_json::from_value(json!({ "midTurnDelivery": "interrupt_immediate" })).unwrap();
        assert_eq!(
            aliased.mid_turn_delivery(),
            (
                MidTurnDelivery::Steer,
                Some("interrupt_immediate".to_string())
            ),
            "an alias must be rejected loudly, not accepted as a fourth spelling"
        );
    }

    /// The falsifier for the silent-default trap: an unusable value has to come
    /// back WITH the value, or the caller cannot tell it apart from an absent
    /// key and the user is told nothing.
    #[test]
    fn mid_turn_delivery_reports_an_unrecognized_value_instead_of_swallowing_it() {
        let absent: SessionConfig = serde_json::from_value(json!({})).unwrap();
        assert_eq!(absent.mid_turn_delivery(), (MidTurnDelivery::Steer, None));

        let bad: SessionConfig =
            serde_json::from_value(json!({ "midTurnDelivery": "interupt" })).unwrap();
        assert_eq!(
            bad.mid_turn_delivery(),
            (MidTurnDelivery::Steer, Some("interupt".to_string())),
            "absence and a typo must not resolve to the same observable state"
        );

        let wrong_type: SessionConfig =
            serde_json::from_value(json!({ "midTurnDelivery": 3 })).unwrap();
        assert_eq!(
            wrong_type.mid_turn_delivery(),
            (MidTurnDelivery::Steer, Some("3".to_string()))
        );
    }

    /// A typo in this one key must not cost the user every other session
    /// setting. Decoding straight into the enum would fail the whole subtree,
    /// and the loader reads a failed subtree as absent.
    #[test]
    fn an_unrecognized_delivery_value_does_not_discard_the_rest_of_the_session_config() {
        let config: SessionConfig = serde_json::from_value(json!({
            "midTurnDelivery": "nonsense",
            "gitCheckpoint": true,
        }))
        .unwrap();
        assert_eq!(config.git_checkpoint, Some(true));
        assert_eq!(
            config.mid_turn_delivery(),
            (MidTurnDelivery::Steer, Some("nonsense".to_string()))
        );
    }

    #[test]
    fn invalid_sandbox_profile_shapes_preserve_the_session_subtree_and_raw_value() {
        for invalid in [json!(null), json!(true), json!(7), json!([]), json!({})] {
            let config: SessionConfig = serde_json::from_value(json!({
                "sandboxProfile": invalid.clone(),
                "gitCheckpoint": true,
            }))
            .unwrap();

            assert_eq!(config.git_checkpoint, Some(true));
            assert_eq!(
                config.sandbox_profile,
                Some(SandboxProfileSetting::Unknown(invalid))
            );
        }
    }

    #[test]
    fn invalid_sandbox_profile_survives_the_real_config_file_loader() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"tui":{"session":{"sandboxProfile":null,"gitCheckpoint":true}}}"#,
        )
        .unwrap();

        let config = load_from_path(&path);
        assert_eq!(config.git_checkpoint, Some(true));
        assert_eq!(
            config.sandbox_profile,
            Some(SandboxProfileSetting::Unknown(Value::Null))
        );
    }

    #[test]
    fn language_parser_accepts_codes_and_names() {
        assert_eq!(
            parse_conversation_language("fr").unwrap().unwrap().code,
            "fr"
        );
        assert_eq!(
            parse_conversation_language("Simplified Chinese")
                .unwrap()
                .unwrap()
                .code,
            "zh-Hans"
        );
        assert!(parse_conversation_language("system").unwrap().is_none());
        assert!(parse_conversation_language("klingon").is_none());
    }

    #[test]
    fn persisted_session_config_preserves_unrelated_keys() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            json!({
                "other": true,
                "tui": {
                    "accessibilityMode": "auto"
                }
            })
            .to_string(),
        )
        .unwrap();
        update_at_path(&path, |config| {
            config.conversation_language = Some("fr".to_string());
        })
        .unwrap();
        let raw: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        assert_eq!(raw["other"], json!(true));
        assert_eq!(raw["tui"]["accessibilityMode"], json!("auto"));
        assert_eq!(raw["tui"]["session"]["conversationLanguage"], json!("fr"));
    }

    #[test]
    fn disabled_git_checkpoint_is_an_explicit_persisted_state() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");

        update_at_path(&path, |config| {
            set_git_checkpoint_state(config, false);
        })
        .unwrap();

        assert_eq!(load_from_path(&path).git_checkpoint, Some(false));
    }

    #[test]
    fn git_checkpoint_is_enabled_by_default() {
        assert!(SessionConfig::default().git_checkpoint_enabled());
    }

    #[test]
    fn guard_overlay_projects_local_ml_model() {
        let config = SessionConfig {
            security_mode: Some("local-ml".to_string()),
            guard_model: Some("llama-prompt-guard-2-86m".to_string()),
            ..Default::default()
        };
        let overlay = pipeline_input_overlay(&config);
        assert_eq!(overlay["security_policy"]["mode"], json!("local-ml"));
        assert_eq!(
            overlay["security_policy"]["guard_model"],
            json!("llama-prompt-guard-2-86m")
        );
    }

    #[test]
    fn guard_overlay_uses_default_model_when_only_model_or_mode_is_set() {
        let mode_only = SessionConfig {
            security_mode: Some("local-ml".to_string()),
            ..Default::default()
        };
        assert_eq!(
            pipeline_input_overlay(&mode_only)["security_policy"]["guard_model"],
            json!(DEFAULT_GUARD_MODEL)
        );

        let model_only = SessionConfig {
            guard_model: Some("deberta-v3-prompt-injection-v2".to_string()),
            ..Default::default()
        };
        assert_eq!(
            pipeline_input_overlay(&model_only)["security_policy"]["mode"],
            json!("local-ml")
        );
    }

    #[test]
    fn guard_overlay_omits_model_for_non_local_modes() {
        let config = SessionConfig {
            security_mode: Some("strict".to_string()),
            guard_model: Some("deberta-v3-prompt-injection-v2".to_string()),
            ..Default::default()
        };
        let overlay = pipeline_input_overlay(&config);
        assert_eq!(overlay["security_policy"]["mode"], json!("strict"));
        assert!(overlay["security_policy"].get("guard_model").is_none());
    }

    #[test]
    fn pipeline_input_overlay_merge_preserves_nested_policy_fields() {
        let base = Map::from_iter([(
            "security_policy".to_string(),
            json!({"mode":"local-ml","guard_model":DEFAULT_GUARD_MODEL}),
        )]);
        let env = Map::from_iter([
            ("security_policy".to_string(), json!({"threshold": 95})),
            ("request_model_compaction".to_string(), json!(true)),
        ]);
        let merged = merge_pipeline_input_overlays(base, env);
        assert_eq!(merged["security_policy"]["mode"], json!("local-ml"));
        assert_eq!(merged["security_policy"]["threshold"], json!(95));
        assert_eq!(merged["request_model_compaction"], json!(true));
    }

    #[test]
    fn pipeline_input_overlay_merge_drops_guard_model_when_overlay_changes_mode() {
        let base = Map::from_iter([(
            "security_policy".to_string(),
            json!({"mode":"local-ml","guard_model":DEFAULT_GUARD_MODEL}),
        )]);
        let env = Map::from_iter([("security_policy".to_string(), json!({"mode":"strict"}))]);
        let merged = merge_pipeline_input_overlays(base, env);
        assert_eq!(merged["security_policy"]["mode"], json!("strict"));
        assert!(merged["security_policy"].get("guard_model").is_none());
    }
}
