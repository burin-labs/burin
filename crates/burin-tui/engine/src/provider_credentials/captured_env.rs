//! Freeze only the environment layer's captured auth-reference reads. A
//! missing environment payload remains missing, so later durable layers still
//! resolve through the operator's existing ordered chain and exclusions.

use super::*;
use harn_vm::secrets::{RotationHandle, SecretBytes, SecretError, SecretMeta};

pub(super) fn bind_auth_references(
    chain: ChainSecretProvider,
    ids: BTreeSet<SecretId>,
    captured: Arc<MemorySecretProvider>,
) -> ChainSecretProvider {
    let providers = chain
        .providers()
        .iter()
        .map(|provider| {
            if provider.kind() == "env" && !ids.is_empty() {
                Arc::new(CapturedAuthEnvironment {
                    inner: Arc::clone(provider),
                    ids: ids.clone(),
                    captured: Arc::clone(&captured),
                }) as Arc<dyn SecretProvider>
            } else {
                Arc::clone(provider)
            }
        })
        .collect();
    ChainSecretProvider::new(chain.namespace(), providers).with_excluded(chain.excluded().to_vec())
}

struct CapturedAuthEnvironment {
    inner: Arc<dyn SecretProvider>,
    ids: BTreeSet<SecretId>,
    captured: Arc<MemorySecretProvider>,
}

#[async_trait::async_trait]
impl SecretProvider for CapturedAuthEnvironment {
    async fn get(&self, id: &SecretId) -> std::result::Result<SecretBytes, SecretError> {
        if self.ids.contains(id) {
            self.captured.get(id).await
        } else {
            self.inner.get(id).await
        }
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
