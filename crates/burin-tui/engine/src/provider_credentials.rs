//! Provider credential projection at the shared TUI/headless engine boundary.
//!
//! Burin owns catalog and dotenv precedence. Harn owns opaque references and
//! provider-time resolution. Raw API keys move into a zeroizing, process-local
//! provider before the VM starts. SDK credential inputs stay in the process
//! launch snapshot for provider-managed resolution and receive in-process grants;
//! persistence remains an explicit `/keys` action rather than a startup side
//! effect.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{bail, Context, Result};
use burin_tui_util::provider_env;
use harn_vm::secrets::{
    ChainSecretProvider, EnvSecretProvider, MemorySecretProvider, SecretId, SecretProvider,
    SECRET_REF_SCHEME,
};

const REFERENCE_NAMESPACE: &str = "burin.provider_auth";
pub(crate) const SECRET_PROVIDER_CHAIN_ENV: &str = "HARN_SECRET_PROVIDERS";
const SECRET_NAMESPACE_ENV: &str = "HARN_SECRET_NAMESPACE";

mod captured_env;
mod captured_launch;
mod github_cli;
pub use github_cli::harn_carries_login_grant;
mod saved_store;
pub(crate) use captured_launch::captured_operator_secret_chain;
pub(crate) use captured_launch::{captured_host_inputs, project_captured_credentials};
pub(crate) use github_cli::{
    layer as with_github_cli_login, GithubCliLogin, EXPOSED_AS as GITHUB_LOGIN_ENV,
};

pub(crate) type SessionProviderCredentials = Arc<dyn SecretProvider>;

fn chain_names_env(chain: &str) -> bool {
    chain
        .split(',')
        .any(|name| name.trim().eq_ignore_ascii_case("env"))
}

/// Classification of the host's payload handoff. General environment lookup,
/// collision handling and grant precedence remain Harn-owned.
/// Child admission shares the same rule, so it has one owner.
pub(crate) fn is_secret_payload(name: &str) -> bool {
    burin_tui_util::repo_command::is_secret_payload_env(name)
}

/// The secret chain every child of the run holds: its own environment, and
/// no store.
///
/// The run's own chain names the store this process resolves credentials
/// from. A non-interactive run on Unix selects the durable file store and
/// writes `HARN_SECRET_PROVIDERS=file` beside `HARN_SECRET_FILE_PATH`, and
/// handing a child the first without the second made every `harn` command the
/// model ran fail before it started (bc#10392). Handing it the path instead
/// would tell a model-run command where the credential store lives. Neither
/// is needed: no child holds a provider credential (bc#9611), so a store or
/// keychain chain gives it nothing to resolve. `env` is also the chain
/// `harnw test` and Burin's own Harn children use.
///
/// Stated as a literal because the launcher holds the run's chain, not the
/// children's. In-process readers are unaffected: Harn resolves its own chain
/// from the process environment, which this grant does not touch.
pub(crate) fn child_secret_chain_grant() -> harn_vm::security::GrantSpec {
    harn_vm::security::GrantSpec {
        name: "burin-child-secret-chain".to_string(),
        source: harn_vm::security::GrantSourceSpec::Literal {
            value: "env".to_string(),
        },
        expose_as_env: Some(SECRET_PROVIDER_CHAIN_ENV.to_string()),
        for_command: None,
        expose_to: harn_vm::security::GrantAudience::Session,
    }
}

fn session_provider(mut layers: Vec<Arc<dyn SecretProvider>>) -> SessionProviderCredentials {
    if layers.len() == 1 {
        return layers.remove(0);
    }
    if layers.is_empty() {
        return Arc::new(MemorySecretProvider::new("burin-session"));
    }
    Arc::new(ChainSecretProvider::new("burin-session", layers))
}

enum SessionSecretBackend {
    MemoryOnly {
        ambient_chain: &'static str,
    },
    Configured {
        chain: String,
        file_path: Option<PathBuf>,
        /// Host-selected backend rather than an explicit operator chain.
        fallback: Option<&'static str>,
    },
}

fn select_secret_backend(
    requested: &str,
    interactivity: crate::EngineInteractivity,
    staged: usize,
    access: burin_tui_host::HarnSecretStoreAccess,
) -> Result<SessionSecretBackend> {
    let requested = requested.trim();
    if !requested.is_empty() {
        let names = requested
            .split(',')
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .collect::<Vec<_>>();
        let uses_file = names.contains(&"file");
        if uses_file && names.iter().any(|name| *name != "file") {
            bail!("HARN_SECRET_PROVIDERS mixes file with another backend; choose one durable store for grant, verification, and revocation");
        }
        if names.contains(&"keyring") && !access.allows_system_store {
            bail!("HARN_SECRET_PROVIDERS requests keyring but system secret storage is disabled");
        }
        let file_path = if uses_file {
            Some(access.file_path.context("HARN_SECRET_PROVIDERS requests file but no permitted host secret store is available")?)
        } else {
            None
        };
        return Ok(SessionSecretBackend::Configured {
            chain: requested.into(),
            file_path,
            fallback: None,
        });
    }

    if cfg!(unix) {
        if let Some(path) = access.file_path {
            if interactivity == crate::EngineInteractivity::NonInteractive
                || path
                    .try_exists()
                    .context("inspect the host's private Harn secret store")?
            {
                return Ok(SessionSecretBackend::Configured {
                    chain: "file".into(),
                    file_path: Some(path),
                    fallback: Some("file"),
                });
            }
        }
    }
    let ambient_chain =
        if interactivity == crate::EngineInteractivity::Interactive && access.allows_system_store {
            "keyring"
        } else {
            "env"
        };
    if staged > 0 || ambient_chain == "env" {
        return Ok(SessionSecretBackend::MemoryOnly { ambient_chain });
    }
    Ok(SessionSecretBackend::Configured {
        chain: ambient_chain.into(),
        file_path: None,
        fallback: Some(ambient_chain),
    })
}

pub(crate) fn harn_provider_auth_env_keys() -> BTreeSet<String> {
    harn_vm::llm_config::provider_names()
        .into_iter()
        .filter_map(|provider| harn_vm::llm_config::provider_config(&provider))
        .flat_map(|provider| harn_vm::llm_config::auth_env_names(&provider.auth_env))
        .collect()
}

pub(crate) fn sdk_credential_environment(project_root: &Path) -> BTreeMap<String, String> {
    let mut environment = provider_env::dotenv_environment_for_keys(
        &project_root.to_string_lossy(),
        &harn_provider_launch_env_keys(),
    );
    if let Some(catalog) = burin_tui_util::model_catalog::ProviderCatalog::load_for_project(
        &project_root.to_string_lossy(),
    ) {
        environment.extend(provider_env::dotenv_environment_for_keys(
            &project_root.to_string_lossy(),
            &provider_env::catalog_runtime_env_keys(&catalog),
        ));
    }
    environment
}

pub(crate) fn harn_provider_in_process_env_keys() -> BTreeSet<String> {
    let mut names = harn_provider_auth_env_keys();
    for provider in harn_vm::llm_config::provider_names()
        .into_iter()
        .filter_map(|provider| harn_vm::llm_config::provider_config(&provider))
    {
        names.extend(provider.credential_env);
    }
    names
}

pub(crate) fn harn_provider_launch_env_keys() -> BTreeSet<String> {
    harn_vm::llm_config::provider_names()
        .into_iter()
        .filter_map(|provider| harn_vm::llm_config::provider_config(&provider))
        .flat_map(|provider| {
            let mut names = harn_vm::llm_config::auth_env_names(&provider.auth_env);
            names.extend(provider.credential_env);
            names.extend(provider.base_url_env);
            names.extend(provider.region_env);
            names
        })
        .collect()
}

fn reference_for(env_key: &str) -> String {
    format!(
        "{SECRET_REF_SCHEME}{REFERENCE_NAMESPACE}/{}",
        normalized_name(env_key)
    )
}

fn secret_id_for(env_key: &str) -> SecretId {
    SecretId::new(REFERENCE_NAMESPACE, normalized_name(env_key))
}

fn normalized_name(env_key: &str) -> String {
    env_key
        .chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() {
                character.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect()
}

#[cfg(test)]
#[path = "provider_credentials/tests.rs"]
mod tests;

#[cfg(test)]
#[path = "provider_credentials/captured_chain_tests.rs"]
mod captured_chain_tests;
