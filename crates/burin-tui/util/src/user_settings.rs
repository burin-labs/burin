//! Reading and changing `~/.burin/config.json` one registry key at a time.
//!
//! This is the agent's way into the settings file: a person says "turn on
//! notifications" and the agent lists the keys, picks one, and sets it. Every
//! decision comes from `spec/config-schema.json`, the file's one owner, so the
//! agent can only name a key the registry lists, only write a value of that
//! key's type, and only change a key whose row says `agent_write: true`.
//!
//! A key without that mark is readable but not writable here. Settings writes
//! share the edit approval tier, and edits are auto-accepted by default, so an
//! instruction the agent reads in a repository file could apply a marked key
//! without a prompt. Only cosmetic preferences are marked. The keys left
//! unmarked decide what the agent itself may do (approval, sandbox, privacy,
//! spending, services, permissions), which provider receives session or file
//! content (side-feature model choices), which alerts reach the person
//! (signals switches, severity, muted monitors, fallback), or whether a
//! destructive action asks first (rewind confirmation), plus transaction-owned
//! fields. Those stay with the person's own controls, and a refusal names that
//! control. A marked number is held to its registry bounds, because a value its
//! typed reader cannot decode resets that reader's whole block.
//!
//! The write goes through [`config_file::update_subtree`] on the leaf alone,
//! which applies only the changed value onto the raw document. Every other key,
//! including keys this build does not know, is carried over unchanged. That is
//! the two-writer rule: the desktop app and the terminal app both write this
//! file, and a writer that re-encoded the whole document from its own typed
//! view would drop whatever the other one added.

use std::fmt;
use std::path::Path;
use std::sync::OnceLock;

use serde_json::{json, Value};

use crate::config_file::{self, ConfigFileError};

const REGISTRY: &str = include_str!("../../../../spec/config-schema.json");

/// One registry row, as the agent sees it.
#[derive(Debug, Clone)]
struct SettingRow {
    path: String,
    kind: String,
    values: Option<Vec<String>>,
    default: Value,
    summary: String,
    set_by: Option<String>,
    agent_write: bool,
    managed: bool,
    /// Inclusive bounds for an integer or number. Every agent-writable numeric
    /// row declares both, so a write can never leave the domain the typed
    /// readers decode; a reader that fails to decode drops the whole block.
    minimum: Option<f64>,
    maximum: Option<f64>,
}

fn rows() -> &'static [SettingRow] {
    static ROWS: OnceLock<Vec<SettingRow>> = OnceLock::new();
    ROWS.get_or_init(|| {
        let registry: Value =
            serde_json::from_str(REGISTRY).expect("spec/config-schema.json parses");
        registry["blocks"]
            .as_array()
            .expect("registry has blocks")
            .iter()
            .flat_map(|block| block["keys"].as_array().expect("block has keys"))
            .map(|key| {
                let row = SettingRow {
                    path: key["path"].as_str().expect("key has a path").to_string(),
                    kind: key["type"].as_str().expect("key has a type").to_string(),
                    values: key["values"].as_array().map(|values| {
                        values
                            .iter()
                            .map(|value| {
                                value.as_str().expect("enum values are strings").to_string()
                            })
                            .collect()
                    }),
                    default: key.get("default").cloned().unwrap_or(Value::Null),
                    summary: key["summary"].as_str().unwrap_or_default().to_string(),
                    set_by: key["set_by"].as_str().map(str::to_string),
                    agent_write: key["agent_write"] == true,
                    managed: key["managed"] == true,
                    minimum: key["minimum"].as_f64(),
                    maximum: key["maximum"].as_f64(),
                };
                assert!(
                    !row.agent_write
                        || !matches!(row.kind.as_str(), "integer" | "number")
                        || (row.minimum.is_some() && row.maximum.is_some()),
                    "{}: an agent-writable number needs a minimum and a maximum",
                    row.path
                );
                row
            })
            .collect()
    })
}

/// Why a settings change was refused or failed.
#[derive(Debug)]
pub enum SettingError {
    /// No registry row has this key. Carries the closest keys it does have.
    UnknownKey { key: String, close: Vec<String> },
    /// The key exists, but only the person's own controls may change it.
    NotAgentWritable { key: String, set_by: Option<String> },
    /// The value does not have the key's registry type.
    WrongType { key: String, expected: String },
    /// The settings file could not be read or written.
    File(ConfigFileError),
}

impl fmt::Display for SettingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SettingError::UnknownKey { key, close } if close.is_empty() => {
                write!(
                    f,
                    "There is no setting named `{key}`. Use list_settings to see every key."
                )
            }
            SettingError::UnknownKey { key, close } => write!(
                f,
                "There is no setting named `{key}`. Closest: {}.",
                close
                    .iter()
                    .map(|path| format!("`{path}`"))
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
            SettingError::NotAgentWritable { key, set_by } => {
                write!(
                    f,
                    "The agent may not change `{key}`; only you can change it."
                )?;
                match set_by.as_deref() {
                    Some("Edit the file") | None => {
                        f.write_str(" Edit ~/.burin/config.json yourself.")
                    }
                    Some(control) => write!(f, " Use {control}."),
                }
            }
            SettingError::WrongType { key, expected } => {
                write!(f, "`{key}` takes {expected}.")
            }
            SettingError::File(error) => write!(f, "The settings file was not changed: {error}"),
        }
    }
}

impl std::error::Error for SettingError {}

/// Every registry key with its type, current value, and whether the agent may
/// change it. Transaction-owned keys are left out; the file holds no secrets.
pub fn list(config_path: &Path) -> Result<Value, SettingError> {
    let root = Value::Object(config_file::read_document(config_path).map_err(SettingError::File)?);
    let settings: Vec<Value> = rows()
        .iter()
        .filter(|row| !row.managed)
        .map(|row| {
            let mut entry = json!({
                "key": row.path,
                "type": row.kind,
                "value": leaf(&root, &row.path).cloned(),
                "default": row.default,
                "summary": row.summary,
                "agentCanChange": row.agent_write,
            });
            if let Some(values) = &row.values {
                entry["values"] = json!(values);
            }
            if !row.agent_write {
                if let Some(set_by) = &row.set_by {
                    entry["setBy"] = json!(set_by);
                }
            }
            entry
        })
        .collect();
    Ok(json!({ "settings": settings }))
}

/// Validate `value` against `key`'s registry row and write that one leaf.
///
/// Returns `{key, previous, value}` with the value as stored.
pub fn set(config_path: &Path, key: &str, value: &Value) -> Result<Value, SettingError> {
    let key = key.trim();
    let Some(row) = rows().iter().find(|row| row.path == key) else {
        return Err(SettingError::UnknownKey {
            key: key.to_string(),
            close: close_matches(key),
        });
    };
    if row.managed || !row.agent_write {
        return Err(SettingError::NotAgentWritable {
            key: row.path.clone(),
            set_by: row.set_by.clone(),
        });
    }
    let normalized = normalize(row, value)
        .filter(|value| in_range(row, value))
        .ok_or_else(|| SettingError::WrongType {
            key: row.path.clone(),
            expected: expected_text(row),
        })?;
    let segments: Vec<&str> = row.path.split('.').collect();
    let mut previous = Value::Null;
    config_file::update_subtree::<Value>(config_path, &segments, |stored| {
        previous = std::mem::replace(stored, normalized.clone());
    })
    .map_err(SettingError::File)?;
    Ok(json!({ "key": row.path, "previous": previous, "value": normalized }))
}

fn leaf<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    path.split('.')
        .try_fold(root, |node, segment| node.get(segment))
}

/// Accept the value in its JSON type or as the text the tool sends (`"true"`,
/// `"30"`, `"[\"a\"]"`). Anything else is refused.
fn normalize(row: &SettingRow, value: &Value) -> Option<Value> {
    let text = value.as_str().map(str::trim);
    match row.kind.as_str() {
        "boolean" => match (value, text) {
            (Value::Bool(_), _) => Some(value.clone()),
            (_, Some("true")) => Some(Value::Bool(true)),
            (_, Some("false")) => Some(Value::Bool(false)),
            _ => None,
        },
        "integer" => match (value, text) {
            (Value::Number(number), _) if number.is_i64() || number.is_u64() => Some(value.clone()),
            (_, Some(text)) => text.parse::<i64>().ok().map(Value::from),
            _ => None,
        },
        "number" => match (value, text) {
            (Value::Number(_), _) => Some(value.clone()),
            (_, Some(text)) => text
                .parse::<f64>()
                .ok()
                .and_then(serde_json::Number::from_f64)
                .map(Value::Number),
            _ => None,
        },
        "string" => value.is_string().then(|| value.clone()),
        "string[]" => {
            let list = match text {
                Some(text) => serde_json::from_str::<Value>(text).ok()?,
                None => value.clone(),
            };
            list.as_array()
                .filter(|items| items.iter().all(Value::is_string))
                .map(|_| list.clone())
        }
        "enum" => {
            let text = text?;
            row.values
                .as_ref()?
                .iter()
                .any(|allowed| allowed == text)
                .then(|| Value::String(text.to_string()))
        }
        _ => None,
    }
}

/// Whether a normalized number sits inside the row's inclusive bounds. Values
/// of other types, and rows without bounds, pass.
fn in_range(row: &SettingRow, value: &Value) -> bool {
    let Some(number) = value.as_number() else {
        return true;
    };
    // An integer beyond i64 or u64 has no f64-exact form, but it is outside
    // every declared bound anyway, so the lossy reading still refuses it.
    let number = number.as_f64().unwrap_or(f64::NAN);
    row.minimum.is_none_or(|minimum| number >= minimum)
        && row.maximum.is_none_or(|maximum| number <= maximum)
}

fn expected_text(row: &SettingRow) -> String {
    let range = match (row.minimum, row.maximum) {
        (Some(minimum), Some(maximum)) => format!(" from {minimum} to {maximum}"),
        (Some(minimum), None) => format!(" of at least {minimum}"),
        (None, Some(maximum)) => format!(" of at most {maximum}"),
        (None, None) => String::new(),
    };
    match row.kind.as_str() {
        "boolean" => "true or false".to_string(),
        "integer" => format!("a whole number{range}"),
        "number" => format!("a number{range}"),
        "string" => "a string".to_string(),
        "string[]" => "a list of strings".to_string(),
        "enum" => format!(
            "one of {}",
            row.values
                .as_deref()
                .unwrap_or_default()
                .iter()
                .map(|value| format!("`{value}`"))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        other => other.to_string(),
    }
}

/// Up to three registry keys nearest to `key` by Jaro-Winkler similarity: the
/// whole dotted path when `key` names one, otherwise the last segment, so
/// "mouse" finds `tui.mouse` and "notifications.enable" finds its block first.
fn close_matches(key: &str) -> Vec<String> {
    let wanted = key.to_ascii_lowercase();
    let mut scored: Vec<(f64, &str)> = rows()
        .iter()
        .filter(|row| !row.managed)
        .map(|row| {
            let path = row.path.to_ascii_lowercase();
            let candidate = if wanted.contains('.') {
                path.as_str()
            } else {
                path.rsplit('.').next().unwrap_or(&path)
            };
            (strsim::jaro_winkler(&wanted, candidate), row.path.as_str())
        })
        .filter(|(score, _)| *score >= CLOSE_MATCH_FLOOR)
        .collect();
    scored.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.cmp(b.1)));
    scored
        .into_iter()
        .take(3)
        .map(|(_, path)| path.to_string())
        .collect()
}

/// Below this similarity a suggestion is noise rather than a likely typo.
const CLOSE_MATCH_FLOOR: f64 = 0.8;
