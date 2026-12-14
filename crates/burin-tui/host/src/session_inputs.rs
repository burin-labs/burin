//! Session input presentation and custody shared by the IDE and terminal.
//! Harn owns input semantics; this module owns local preferences and saving.

use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, Zeroizing};

use crate::credentials::ProviderCredentialStore;
use harn_execution_policy::session_inputs::SessionInputs;
pub use harn_execution_policy::session_inputs::{
    InputDescription, InputKind, InputLifetime, InputSpec, InputUsage,
};

const VAULT_PREFIX: &str = "burin-session-input/";
mod configuration;
#[cfg(test)]
mod tests;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum InputRetention {
    #[default]
    Session,
    Duration {
        minutes: u32,
    },
    Saved,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InputPreferences {
    pub default_retention: InputRetention,
    pub erase_clipboard_after_adding: bool,
}

impl Default for InputPreferences {
    fn default() -> Self {
        Self {
            default_retention: InputRetention::Session,
            erase_clipboard_after_adding: true,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InputManagerError {
    InvalidInput { reason: String },
    SecureStorageUnavailable,
    StorageFailed,
    InvalidPreferences,
    MissingSavedInput,
    InvalidConfiguration,
    SessionChanged,
}

impl std::fmt::Display for InputManagerError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::InvalidInput { reason } => reason,
            Self::SecureStorageUnavailable => "Secure storage is unavailable. Use this session only, or configure an encrypted credential store.",
            Self::StorageFailed => "Could not save this change. Try again.",
            Self::InvalidPreferences => "Secret and variable preferences could not be read. Check the sessionInputs section in your Burin settings file.",
            Self::MissingSavedInput => "That saved input is unavailable. Add it again to continue.",
            Self::InvalidConfiguration => "The input configuration is invalid. Use named environment sources or saved inputs; keep secret values out of the file.",
            Self::SessionChanged => "The conversation changed before this input was added. Add it again to use it here.",
        })
    }
}

impl std::error::Error for InputManagerError {}

impl From<harn_execution_policy::session_inputs::InputError> for InputManagerError {
    fn from(error: harn_execution_policy::session_inputs::InputError) -> Self {
        Self::InvalidInput {
            reason: error.to_string(),
        }
    }
}

/// One instance per conversation/window. No private values enter config files.
pub struct SessionInputManager {
    inputs: Mutex<SessionInputs>,
    writes: Mutex<()>,
    source_id: Mutex<Option<String>>,
    config_path: Option<PathBuf>,
    credential_store_path: Option<PathBuf>,
}

impl Default for SessionInputManager {
    fn default() -> Self {
        Self::new(
            burin_tui_util::paths::burin_home().map(|root| root.join("config.json")),
            None,
        )
    }
}

impl std::fmt::Debug for SessionInputManager {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("SessionInputManager")
            .finish_non_exhaustive()
    }
}

impl SessionInputManager {
    pub fn new(config_path: Option<PathBuf>, credential_store_path: Option<PathBuf>) -> Self {
        Self {
            inputs: Mutex::default(),
            writes: Mutex::default(),
            source_id: Mutex::default(),
            config_path,
            credential_store_path,
        }
    }

    pub fn spec(
        name: String,
        kind: InputKind,
        retention: InputRetention,
        websites: Vec<String>,
        now_ms: u64,
    ) -> Result<InputSpec, InputManagerError> {
        let lifetime = match retention {
            InputRetention::Session => InputLifetime::Session,
            InputRetention::Saved => InputLifetime::Saved,
            InputRetention::Duration { minutes } if minutes > 0 => InputLifetime::Until {
                unix_ms: now_ms
                    .checked_add(u64::from(minutes) * 60_000)
                    .ok_or_else(|| InputManagerError::InvalidInput {
                        reason: "Choose a shorter duration.".into(),
                    })?,
            },
            _ => {
                return Err(InputManagerError::InvalidInput {
                    reason: "Choose a duration of at least one minute.".into(),
                })
            }
        };
        let usage = if websites.is_empty() {
            InputUsage::SessionTools
        } else {
            InputUsage::Websites {
                origins: websites
                    .into_iter()
                    .map(|site| {
                        let site = site.trim();
                        if site.contains("://") {
                            site.to_owned()
                        } else {
                            format!("https://{site}")
                        }
                    })
                    .collect(),
            }
        };
        Ok(InputSpec {
            name,
            kind,
            lifetime,
            usage,
        }
        .validate(now_ms)?)
    }

    pub fn list(&self, now_ms: u64) -> Vec<InputDescription> {
        self.inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .list(now_ms)
    }

    pub fn revision(&self, now_ms: u64) -> u64 {
        self.inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .revision(now_ms)
    }

    pub fn put(
        &self,
        spec: InputSpec,
        value: String,
        replace: bool,
        now_ms: u64,
    ) -> Result<InputDescription, InputManagerError> {
        let started = std::time::Instant::now();
        let mut value = Zeroizing::new(value);
        let _write = self
            .writes
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let (spec, revision) = {
            let mut inputs = self
                .inputs
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let spec = inputs.validate_put(spec, &value, replace, now_ms)?;
            (spec, inputs.revision(now_ms))
        };
        if spec.lifetime == InputLifetime::Saved {
            let store = self.secure_store()?;
            let encoded = Zeroizing::new(
                serde_json::to_string(&SavedInput {
                    spec: spec.clone(),
                    value: value.to_string(),
                })
                .map_err(|_| InputManagerError::StorageFailed)?,
            );
            store
                .set(&format!("{VAULT_PREFIX}{}", spec.name), &encoded)
                .map_err(|_| InputManagerError::StorageFailed)?;
        }
        self.commit(
            revision,
            spec,
            std::mem::take(&mut *value),
            replace,
            elapsed_now(now_ms, started),
        )
    }

    pub fn remove(&self, name: &str) -> bool {
        self.inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .remove(name)
    }

    pub fn saved(&self, now_ms: u64) -> Result<Vec<InputDescription>, InputManagerError> {
        let store = self.secure_store()?;
        let accounts = store.list().map_err(|_| InputManagerError::StorageFailed)?;
        let mut descriptions = Vec::new();
        for account in accounts
            .into_iter()
            .filter(|account| account.starts_with(VAULT_PREFIX))
        {
            let saved = load_saved(&store, &account)?;
            let mut preview = SessionInputs::default();
            descriptions.push(preview.put(
                saved.spec.clone(),
                saved.value.clone(),
                false,
                now_ms,
            )?);
        }
        Ok(descriptions)
    }

    pub fn use_saved(
        &self,
        name: &str,
        expected_kind: Option<InputKind>,
        replace: bool,
        now_ms: u64,
    ) -> Result<InputDescription, InputManagerError> {
        let started = std::time::Instant::now();
        let _write = self
            .writes
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let revision = self.revision(now_ms);
        let store = self.secure_store()?;
        let mut saved = load_saved(&store, &format!("{VAULT_PREFIX}{name}"))?;
        if expected_kind.is_some_and(|kind| saved.spec.kind != kind) {
            return Err(InputManagerError::InvalidInput {
                reason: "That saved input has a different kind. Use /secrets for secrets or /variables for variables.".into(),
            });
        }
        self.commit(
            revision,
            saved.spec.clone(),
            std::mem::take(&mut saved.value),
            replace,
            elapsed_now(now_ms, started),
        )
    }

    pub fn delete_saved(&self, name: &str) -> Result<(), InputManagerError> {
        self.secure_store()?
            .delete(&format!("{VAULT_PREFIX}{name}"))
            .map_err(|_| InputManagerError::StorageFailed)
    }

    /// For the private control channel only. Callers must never log or persist these
    /// frames, or pass them through model/tool/transcript input.
    pub fn private_control_frames(
        &self,
        session_id: &str,
        now_ms: u64,
    ) -> Result<Vec<String>, InputManagerError> {
        let mut inputs = self
            .inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if inputs.revision(now_ms) == 0 {
            return Ok(Vec::new());
        }
        let mut source = self
            .source_id
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if source.is_none() && (inputs.is_closed() || inputs.list(now_ms).is_empty()) {
            return Ok(Vec::new());
        }
        if source.is_none() {
            let mut bytes = [0; 16];
            getrandom::fill(&mut bytes).map_err(|_| InputManagerError::StorageFailed)?;
            *source = Some(hex::encode(bytes));
        }
        let mut snapshot = Zeroizing::new(Vec::new());
        inputs.write_private_snapshot(source.as_deref().unwrap(), now_ms, &mut *snapshot)?;
        let snapshot =
            std::str::from_utf8(&snapshot).map_err(|_| InputManagerError::StorageFailed)?;
        let session =
            serde_json::to_string(session_id).map_err(|_| InputManagerError::StorageFailed)?;
        Ok(vec![format!(
            "{{\"sessionId\":{session},\"command\":{{\"kind\":\"sync\",\"snapshot\":{snapshot}}}}}"
        )])
    }

    pub fn preferences(&self) -> Result<InputPreferences, InputManagerError> {
        let Some(path) = &self.config_path else {
            return Ok(InputPreferences::default());
        };
        burin_tui_util::config_file::read_subtree(path, &["sessionInputs"])
            .map(Option::unwrap_or_default)
            .map_err(|_| InputManagerError::InvalidPreferences)
    }

    pub fn save_preferences(&self, preferences: InputPreferences) -> Result<(), InputManagerError> {
        if matches!(
            preferences.default_retention,
            InputRetention::Duration { minutes: 0 }
        ) {
            return Err(InputManagerError::InvalidPreferences);
        }
        let path = self
            .config_path
            .as_ref()
            .ok_or(InputManagerError::StorageFailed)?;
        burin_tui_util::config_file::update_subtree(path, &["sessionInputs"], |current| {
            *current = preferences;
        })
        .map(|_: InputPreferences| ())
        .map_err(|_| InputManagerError::StorageFailed)
    }

    pub fn close(&self) {
        self.inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .close();
    }

    pub fn reset(&self) {
        self.inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .reset();
    }

    fn secure_store(&self) -> Result<ProviderCredentialStore, InputManagerError> {
        let store = match self.credential_store_path.as_deref() {
            Some(path) => ProviderCredentialStore::resolve(Some(path)),
            None => ProviderCredentialStore::new(),
        }
        .map_err(|_| InputManagerError::SecureStorageUnavailable)?;
        if !store.backend().is_encrypted_at_rest() {
            return Err(InputManagerError::SecureStorageUnavailable);
        }
        Ok(store)
    }

    fn commit(
        &self,
        revision: u64,
        spec: InputSpec,
        value: String,
        replace: bool,
        now_ms: u64,
    ) -> Result<InputDescription, InputManagerError> {
        let mut value = Zeroizing::new(value);
        let mut inputs = self
            .inputs
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if inputs.revision(now_ms) != revision {
            return Err(InputManagerError::SessionChanged);
        }
        Ok(inputs.put(spec, std::mem::take(&mut *value), replace, now_ms)?)
    }
}

fn elapsed_now(now_ms: u64, started: std::time::Instant) -> u64 {
    now_ms.saturating_add(u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SavedInput {
    spec: InputSpec,
    value: String,
}

impl Drop for SavedInput {
    fn drop(&mut self) {
        self.value.zeroize();
    }
}

fn load_saved(
    store: &ProviderCredentialStore,
    account: &str,
) -> Result<SavedInput, InputManagerError> {
    let encoded = Zeroizing::new(
        store
            .get(account)
            .map_err(|_| InputManagerError::StorageFailed)?
            .ok_or(InputManagerError::MissingSavedInput)?,
    );
    let saved: SavedInput =
        serde_json::from_str(&encoded).map_err(|_| InputManagerError::StorageFailed)?;
    if account.strip_prefix(VAULT_PREFIX) != Some(saved.spec.name.as_str())
        || saved.spec.lifetime != InputLifetime::Saved
    {
        return Err(InputManagerError::StorageFailed);
    }
    Ok(saved)
}

impl crate::BurinHostResponder {
    pub(super) fn dispatch_session_inputs(
        &self,
        operation: &str,
        args: &serde_json::Value,
    ) -> burin_tui_protocol::HostResponse {
        use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
        let manager = &self.config.session_inputs;
        let now_ms =
            u64::try_from(time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000)
                .unwrap_or_default();
        let result = match operation {
            "list" => serde_json::json!({"inputs":manager.list(now_ms)}),
            "remove" => {
                let Some(name) = args.get("name").and_then(serde_json::Value::as_str) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "An input name is required.".into(),
                    };
                };
                serde_json::json!({"removed":manager.remove(name)})
            }
            "request" => {
                let Some(name) = args.get("name").and_then(serde_json::Value::as_str) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "An input name is required.".into(),
                    };
                };
                if let Err(error) = Self::validate_requested_input_name(name, now_ms) {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: error.to_string(),
                    };
                }
                let entry = if self.config.interactive_user_present {
                    format!("Add {name} with /secrets add {name}.")
                } else {
                    format!("Stop this run and relaunch with --session-inputs PATH after configuring {name} from an environment reference or saved input.")
                };
                serde_json::json!({"status":"needs_input", "name":name,
                    "message":format!("{entry} Its value must not be pasted into the conversation.")})
            }
            _ => return crate::unsupported_host_call(&format!("session_inputs.{operation}")),
        };
        HostResponse::Ok(result)
    }

    fn validate_requested_input_name(name: &str, now_ms: u64) -> Result<(), InputManagerError> {
        SessionInputManager::spec(
            name.to_owned(),
            InputKind::Secret,
            InputRetention::Session,
            Vec::new(),
            now_ms,
        )
        .map(|_| ())
    }
}
