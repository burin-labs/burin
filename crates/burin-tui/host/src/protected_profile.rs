use std::path::{Path, PathBuf};
use std::time::Duration;

use burin_tui_protected_profile::{
    DisclosureAuthorization, DisclosurePolicy, DisclosureRequest, DisclosureSource,
    ProfileCipherKey, ProfileError, ProtectedProfileStore,
};
use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
use serde::Deserialize;
use serde_json::Value;

use crate::credentials::ProviderCredentialStore;
use crate::private_file_transaction::FileTransaction;
use crate::{unsupported_host_call, BurinHostResponder};

const PROFILE_KEY_ACCOUNT: &str = "burin-protected-profile-key-v1";
const PROFILE_KEY_LOOKUP_TIMEOUT: Duration = Duration::from_secs(60);

/// Product boundary for encrypted profile storage and key custody.
///
/// UI surfaces use this type instead of learning the keychain account or file
/// format. The model-callable host exposes only `status` and `disclose` below.
#[derive(Debug, Clone)]
pub struct ProtectedProfileManager {
    store: ProtectedProfileStore,
    credentials: ProviderCredentialStore,
    transaction: FileTransaction,
}

impl ProtectedProfileManager {
    pub fn new(
        profile_path: impl Into<PathBuf>,
        credential_store_path: Option<&Path>,
    ) -> Result<Self, ProfileError> {
        let credentials = match credential_store_path {
            Some(path) => ProviderCredentialStore::resolve(Some(path)),
            None => ProviderCredentialStore::new(),
        }
        .map_err(credential_error)?;
        let profile_path = profile_path.into();
        Ok(Self {
            transaction: FileTransaction::private(&profile_path),
            store: ProtectedProfileStore::new(profile_path),
            credentials,
        })
    }

    pub fn status(
        &self,
    ) -> Result<burin_tui_protected_profile::ProtectedProfileStatus, ProfileError> {
        self.transaction.with_lock(
            || {
                let key = if self.store.path().exists() {
                    Some(self.require_key()?)
                } else {
                    None
                };
                self.store.status(key.as_ref())
            },
            transaction_error,
        )
    }

    pub fn save(
        &self,
        profile: &burin_tui_protected_profile::ProtectedProfile,
    ) -> Result<(), ProfileError> {
        self.transaction.with_lock(
            || {
                let existing = self.load_key()?;
                let (key, created) = match existing {
                    Some(key) => (key, false),
                    None => (ProfileCipherKey::generate()?, true),
                };
                if created {
                    let encoded = key.expose_base64_for_key_store();
                    self.credentials
                        .set(PROFILE_KEY_ACCOUNT, &encoded)
                        .map_err(credential_error)?;
                }
                if let Err(error) = self.store.save(&key, profile) {
                    if created {
                        let _ = self.credentials.delete(PROFILE_KEY_ACCOUNT);
                    }
                    return Err(error);
                }
                Ok(())
            },
            transaction_error,
        )
    }

    pub fn export(&self) -> Result<burin_tui_protected_profile::ProtectedProfile, ProfileError> {
        self.transaction.with_lock(
            || self.store.export(&self.require_key()?),
            transaction_error,
        )
    }

    pub fn export_to(&self, target: &Path) -> Result<(), ProfileError> {
        self.transaction.with_lock(
            || self.store.export_to(&self.require_key()?, target),
            transaction_error,
        )
    }

    pub fn delete(&self) -> Result<bool, ProfileError> {
        self.transaction.with_lock(
            || {
                let deleted = self.store.delete()?;
                if self.load_key()?.is_some() {
                    self.credentials
                        .delete(PROFILE_KEY_ACCOUNT)
                        .map_err(credential_error)?;
                }
                Ok(deleted)
            },
            transaction_error,
        )
    }

    pub fn disclose(
        &self,
        request: &DisclosureRequest,
        policy: DisclosurePolicy,
        authorization: DisclosureAuthorization,
    ) -> Result<burin_tui_protected_profile::ProtectedProfileDisclosure, ProfileError> {
        let disclose = || {
            let key = if request.source == DisclosureSource::UserProfile {
                Some(self.require_key()?)
            } else {
                None
            };
            self.store
                .disclose(key.as_ref(), request, policy, authorization)
        };
        if request.source == DisclosureSource::UserProfile {
            self.transaction.with_lock(disclose, transaction_error)
        } else {
            disclose()
        }
    }

    fn require_key(&self) -> Result<ProfileCipherKey, ProfileError> {
        self.load_key()?.ok_or(ProfileError::ProfileMissing)
    }

    fn load_key(&self) -> Result<Option<ProfileCipherKey>, ProfileError> {
        let encoded = self
            .credentials
            .get_with_timeout(PROFILE_KEY_ACCOUNT, PROFILE_KEY_LOOKUP_TIMEOUT)
            .map_err(credential_error)?;
        encoded
            .map(|value| ProfileCipherKey::from_base64(&value))
            .transpose()
    }
}

fn transaction_error(error: impl std::fmt::Display) -> ProfileError {
    ProfileError::Storage(format!("protected profile transaction: {error}"))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DiscloseHostRequest {
    request: DisclosureRequest,
    authorization: DisclosureAuthorization,
}

impl BurinHostResponder {
    pub(super) fn dispatch_protected_profile(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "status" => self.protected_profile_status(),
            "disclose" => self.disclose_protected_profile(args),
            _ => unsupported_host_call(&format!("protected_profile.{op}")),
        }
    }

    fn protected_profile_status(&self) -> HostResponse {
        let Some(path) = self.config.protected_profile_path.as_ref() else {
            return profile_error("Protected profile storage is unavailable.");
        };
        let manager = match ProtectedProfileManager::new(
            path,
            self.config.credential_store_path.as_deref(),
        ) {
            Ok(manager) => manager,
            Err(error) => return profile_error(error.to_string()),
        };
        match manager.status() {
            Ok(status) => encode(status),
            Err(error) => profile_error(error.to_string()),
        }
    }

    fn disclose_protected_profile(&self, args: &Value) -> HostResponse {
        let raw = match serde_json::from_value::<DiscloseHostRequest>(args.clone()) {
            Ok(request) => request,
            Err(_) => {
                return profile_error(
                    "The protected profile disclosure request is invalid.".to_string(),
                )
            }
        };
        let Some(path) = self.config.protected_profile_path.as_ref() else {
            return profile_error("Protected profile storage is unavailable.");
        };
        let manager = match ProtectedProfileManager::new(
            path,
            self.config.credential_store_path.as_deref(),
        ) {
            Ok(manager) => manager,
            Err(error) => return profile_error(error.to_string()),
        };
        let managed = self
            .config
            .managed_external_action_policy
            .as_ref()
            .cloned()
            .unwrap_or_default();
        let policy = DisclosurePolicy {
            require_reauthentication: managed.require_reauthentication_for_profile,
            forbid_automatic_disclosure: managed.forbid_automatic_profile_disclosure,
        };
        if policy.require_reauthentication || raw.request.require_reauthentication {
            return profile_error(ProfileError::ReauthenticationUnavailable.to_string());
        }
        match manager.disclose(&raw.request, policy, raw.authorization) {
            Ok(disclosure) => encode(disclosure),
            Err(error) => profile_error(error.to_string()),
        }
    }
}

fn credential_error(error: std::io::Error) -> ProfileError {
    ProfileError::Storage(error.kind().to_string())
}

fn encode(value: impl serde::Serialize) -> HostResponse {
    match serde_json::to_value(value) {
        Ok(value) => HostResponse::Ok(value),
        Err(_) => profile_error("The protected profile response could not be encoded."),
    }
}

fn profile_error(message: impl Into<String>) -> HostResponse {
    HostResponse::Err {
        code: JSONRPC_INVALID_PARAMS,
        message: message.into(),
    }
}

#[cfg(test)]
pub(crate) fn profile_key_account() -> &'static str {
    PROFILE_KEY_ACCOUNT
}
