use std::sync::Arc;

use burin_tui_host::session_inputs::SessionInputManager;
pub use burin_tui_host::session_inputs::{
    InputDescription, InputKind, InputLifetime, InputManagerError, InputPreferences,
    InputRetention, InputSpec, InputUsage,
};

#[uniffi::remote(Enum)]
enum InputKind {
    Secret,
    Variable,
}

#[uniffi::remote(Enum)]
enum InputLifetime {
    Session,
    Until { unix_ms: u64 },
    Saved,
}

#[uniffi::remote(Enum)]
enum InputUsage {
    SessionTools,
    Websites { origins: Vec<String> },
}

#[uniffi::remote(Enum)]
enum InputRetention {
    Session,
    Duration { minutes: u32 },
    Saved,
}

#[uniffi::remote(Record)]
struct InputSpec {
    name: String,
    kind: InputKind,
    lifetime: InputLifetime,
    usage: InputUsage,
}

#[uniffi::remote(Record)]
struct InputDescription {
    spec: InputSpec,
    value: Option<String>,
}

#[uniffi::remote(Record)]
struct InputPreferences {
    default_retention: InputRetention,
    erase_clipboard_after_adding: bool,
}

#[uniffi::remote(Error)]
enum InputManagerError {
    InvalidInput { reason: String },
    SecureStorageUnavailable,
    StorageFailed,
    InvalidPreferences,
    MissingSavedInput,
    InvalidConfiguration,
    SessionChanged,
}

#[derive(uniffi::Object)]
pub struct HostSessionInputs {
    inner: SessionInputManager,
}

#[uniffi::export]
pub fn session_input_error_message(error: InputManagerError) -> String {
    error.to_string()
}

#[uniffi::export]
impl HostSessionInputs {
    /// `may_open_saved_credentials` is the embedding app's own answer. This
    /// library cannot tell an app from a test bundle, and saved inputs stay
    /// unavailable until the app says it is one.
    #[uniffi::constructor]
    pub fn new(may_open_saved_credentials: bool) -> Arc<Self> {
        if may_open_saved_credentials {
            burin_tui_host::declare_burin_process();
        }
        Arc::new(Self {
            inner: SessionInputManager::default(),
        })
    }

    pub fn draft(
        &self,
        name: String,
        kind: InputKind,
        retention: InputRetention,
        websites: Vec<String>,
        now_ms: u64,
    ) -> Result<InputSpec, InputManagerError> {
        SessionInputManager::spec(name, kind, retention, websites, now_ms)
    }

    pub fn list(&self, now_ms: u64) -> Vec<InputDescription> {
        self.inner.list(now_ms)
    }

    pub fn description_json(&self, now_ms: u64) -> Result<String, InputManagerError> {
        serde_json::to_string(&self.inner.list(now_ms))
            .map_err(|_| InputManagerError::StorageFailed)
    }

    pub fn put(
        &self,
        spec: InputSpec,
        value: String,
        replace: bool,
        now_ms: u64,
    ) -> Result<InputDescription, InputManagerError> {
        self.inner.put(spec, value, replace, now_ms)
    }

    pub fn remove(&self, name: String) -> bool {
        self.inner.remove(&name)
    }

    pub fn saved(&self, now_ms: u64) -> Result<Vec<InputDescription>, InputManagerError> {
        self.inner.saved(now_ms)
    }

    pub fn use_saved(
        &self,
        name: String,
        replace: bool,
        now_ms: u64,
    ) -> Result<InputDescription, InputManagerError> {
        self.inner.use_saved(&name, None, replace, now_ms)
    }

    pub fn delete_saved(&self, name: String) -> Result<(), InputManagerError> {
        self.inner.delete_saved(&name)
    }

    pub fn preferences(&self) -> Result<InputPreferences, InputManagerError> {
        self.inner.preferences()
    }

    pub fn save_preferences(&self, preferences: InputPreferences) -> Result<(), InputManagerError> {
        self.inner.save_preferences(preferences)
    }

    pub fn private_control_frames(
        &self,
        session_id: String,
        now_ms: u64,
    ) -> Result<Vec<String>, InputManagerError> {
        self.inner.private_control_frames(&session_id, now_ms)
    }

    pub fn close(&self) {
        self.inner.close();
    }
    pub fn reset(&self) {
        self.inner.reset();
    }
}
