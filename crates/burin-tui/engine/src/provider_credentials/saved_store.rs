//! Resolve saved provider keys when dispatch asks for them, including keys
//! added by `/keys` after the session started.

use super::*;
use burin_tui_util::provider_env::DurableCredentialSource;
use harn_vm::secrets::{
    RotationHandle, SecretBytes, SecretDeleteRequest, SecretError, SecretLeaseGrant,
    SecretLeaseRequest, SecretMeta, SecretRotateRequest, SecretRotationReceipt, SecretWriteReceipt,
    SecretWriteRequest,
};

pub(super) struct SavedStore {
    store: burin_tui_host::ProviderCredentialStore,
    providers: BTreeMap<SecretId, String>,
}

pub(super) fn capture(
    captured: &BTreeMap<String, String>,
    auth_names: &BTreeSet<String>,
    replacements: &mut BTreeMap<String, String>,
) -> Option<SavedStore> {
    let project = captured.get("HARN_PROJECT_ROOT")?;
    let catalog = burin_tui_util::model_catalog::ProviderCatalog::load_for_project(project)?;
    let store = burin_tui_host::ProviderCredentialStore::default_durable_source()?;
    if store.is_disabled() {
        return None;
    }
    let mut providers = BTreeMap::new();
    for provider in &catalog.providers {
        if provider.auth.env.iter().any(|name| {
            captured
                .get(name)
                .is_some_and(|value| !value.trim().is_empty())
        }) {
            continue;
        }
        if let Some(name) = provider
            .auth
            .env
            .iter()
            .find(|name| auth_names.contains(*name))
        {
            providers.insert(secret_id_for(name), provider.id.clone());
            replacements.insert(name.clone(), reference_for(name));
        }
    }
    Some(SavedStore { store, providers })
}

pub(super) fn bind(
    inner: SessionProviderCredentials,
    saved: Option<SavedStore>,
) -> SessionProviderCredentials {
    match saved {
        Some(saved) if !saved.providers.is_empty() => Arc::new(SavedKeys { inner, saved }),
        _ => inner,
    }
}

struct SavedKeys {
    inner: SessionProviderCredentials,
    saved: SavedStore,
}

impl SavedKeys {
    fn error(&self, message: impl ToString) -> SecretError {
        SecretError::Backend {
            provider: "burin-provider-credentials".into(),
            message: message.to_string(),
        }
    }
}

#[async_trait::async_trait]
impl SecretProvider for SavedKeys {
    fn allows_local_cli_reads(&self) -> bool {
        self.inner.allows_local_cli_reads()
    }

    async fn get(&self, id: &SecretId) -> std::result::Result<SecretBytes, SecretError> {
        let Some(provider) = self.saved.providers.get(id) else {
            return self.inner.get(id).await;
        };
        let value = self
            .saved
            .store
            .credential(provider)
            .map_err(|error| self.error(error))?
            .map(zeroize::Zeroizing::new);
        match value.filter(|value| !value.trim().is_empty()) {
            Some(value) => Ok(SecretBytes::from(value.as_str())),
            None => self.inner.get(id).await,
        }
    }

    async fn contains(&self, id: &SecretId) -> std::result::Result<bool, SecretError> {
        if let Some(provider) = self.saved.providers.get(id) {
            if self
                .saved
                .store
                .has_current_credential(provider)
                .map_err(|error| self.error(error))?
            {
                return Ok(true);
            }
        }
        self.inner.contains(id).await
    }

    async fn put(&self, id: &SecretId, value: SecretBytes) -> std::result::Result<(), SecretError> {
        self.inner.put(id, value).await
    }

    async fn rotate(&self, id: &SecretId) -> std::result::Result<RotationHandle, SecretError> {
        self.inner.rotate(id).await
    }

    async fn list(&self, prefix: &SecretId) -> std::result::Result<Vec<SecretMeta>, SecretError> {
        self.inner.list(prefix).await
    }

    async fn write_scoped(
        &self,
        request: SecretWriteRequest,
    ) -> std::result::Result<SecretWriteReceipt, SecretError> {
        self.inner.write_scoped(request).await
    }

    async fn delete_scoped(
        &self,
        request: SecretDeleteRequest,
    ) -> std::result::Result<(), SecretError> {
        self.inner.delete_scoped(request).await
    }

    async fn rotate_scoped(
        &self,
        request: SecretRotateRequest,
    ) -> std::result::Result<SecretRotationReceipt, SecretError> {
        self.inner.rotate_scoped(request).await
    }

    async fn lease_scoped(
        &self,
        request: SecretLeaseRequest,
    ) -> std::result::Result<SecretLeaseGrant, SecretError> {
        self.inner.lease_scoped(request).await
    }

    fn namespace(&self) -> &str {
        self.inner.namespace()
    }
    fn supports_versions(&self) -> bool {
        self.inner.supports_versions()
    }
    fn locator(&self, id: &SecretId) -> Option<String> {
        self.inner.locator(id)
    }
    fn kind(&self) -> &str {
        self.inner.kind()
    }
    fn persists_writes(&self) -> bool {
        self.inner.persists_writes()
    }
}
