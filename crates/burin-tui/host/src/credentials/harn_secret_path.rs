//! Host-owned path policy for Harn's explicit durable file adapter.
//!
//! The runtime owns storage and reference resolution. This host decides which
//! private file it may expose, using the same credential-access policy as the
//! native credential store and the same fixed filename as the Swift host.

use std::path::PathBuf;

use super::access_policy::{
    credential_store_override_for, system_credential_access, SystemCredentialAccess,
};

const HARN_STORE_PATH_ENV: &str = "BURIN_HARN_SECRET_STORE_PATH";
const HARN_STORE_FILE_NAME: &str = "harn-secrets.json";

#[derive(Debug)]
pub struct HarnSecretStoreAccess {
    pub file_path: Option<PathBuf>,
    pub allows_system_store: bool,
}

pub fn harn_secret_store_access() -> HarnSecretStoreAccess {
    let configured = std::env::var_os(HARN_STORE_PATH_ENV).filter(|value| !value.is_empty());
    let explicit = credential_store_override_for(
        configured.as_deref(),
        burin_tui_util::test_only_override::test_only_overrides_allowed(),
    );
    let access = system_credential_access();
    HarnSecretStoreAccess {
        file_path: select_path(
            access,
            explicit,
            burin_tui_util::paths::burin_home().map(|root| root.join(HARN_STORE_FILE_NAME)),
        ),
        allows_system_store: access == SystemCredentialAccess::Allowed,
    }
}

/// Every place the store may live: the configured override and the default
/// under the Burin home, whichever this process selected.
pub(super) fn harn_secret_store_paths() -> Vec<PathBuf> {
    std::env::var_os(HARN_STORE_PATH_ENV)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .into_iter()
        .chain(burin_tui_util::paths::burin_home().map(|root| root.join(HARN_STORE_FILE_NAME)))
        .collect()
}

fn select_path(
    access: SystemCredentialAccess,
    explicit: Option<PathBuf>,
    default: Option<PathBuf>,
) -> Option<PathBuf> {
    match access {
        SystemCredentialAccess::SkippedByEnvironment => None,
        SystemCredentialAccess::TestProcess => explicit,
        SystemCredentialAccess::Allowed => explicit.or(default),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disabled_and_hermetic_processes_cannot_reach_the_default_store() {
        let default = Some(PathBuf::from("/user-state/harn-secrets.json"));
        let explicit = Some(PathBuf::from("/private-fixture/secrets.json"));
        assert_eq!(
            select_path(
                SystemCredentialAccess::SkippedByEnvironment,
                explicit.clone(),
                default.clone()
            ),
            None
        );
        assert_eq!(
            select_path(SystemCredentialAccess::TestProcess, None, default.clone()),
            None
        );
        assert_eq!(
            select_path(
                SystemCredentialAccess::TestProcess,
                explicit.clone(),
                default.clone()
            ),
            explicit
        );
        assert_eq!(
            select_path(SystemCredentialAccess::Allowed, None, default.clone()),
            default
        );
    }
}
