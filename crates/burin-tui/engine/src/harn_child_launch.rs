//! Existing contained-child credential boundary over captured project inputs.

use std::collections::{BTreeMap, BTreeSet};
use std::process::Command;

use anyhow::{anyhow, bail, Result};
use burin_tui_util::harn_driver::LaunchCredentials;
use futures_util::FutureExt;
use harn_vm::security::{EnvironmentPolicyKind, LauncherEnvironment};

/// Model helpers use the engine's already selected authority. Driver-owned
/// runtime inputs may change; provider/store/privacy inputs may not.
pub(super) fn captured_model_environment(
    command: &Command,
    capability: &crate::model_child_capability::ModelChildCapability,
) -> Result<(
    BTreeMap<String, String>,
    BTreeSet<harn_vm::secrets::SecretId>,
)> {
    let policy = capability.policy();
    let mut env = harn_vm::security::resolve_env(policy, &|_| None, &|_, _| None)?;
    let credential_names = harn_vm::security::environment_policy::provider_credential_env_names();
    let mut protected = credential_names.clone();
    protected.extend([
        crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV.to_string(),
        harn_vm::secrets::SECRET_FILE_PATH_ENV.to_string(),
        "HARN_SECRET_NAMESPACE".to_string(),
        burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV.to_string(),
    ]);
    for name in &credential_names {
        if let Some(value) = harn_vm::security::lookup_env(policy, name, &|_| None, &|_, _| None)? {
            // Explicit model-helper admission exposes only inputs already held
            // by this engine, including its captured provider SDK inputs.
            env.insert(name.clone(), value);
        }
    }
    let boundary = burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV;
    remove_inputs(&mut env, &[boundary.to_string()]);
    env.insert(
        boundary.to_string(),
        capability.privacy_boundary().to_string(),
    );
    for (name, value) in command.get_envs() {
        let Some(name) = name.to_str() else { continue };
        let protected = protected
            .iter()
            .any(|held| command_name_matches(held, name))
            || crate::provider_credentials::is_secret_payload(name);
        match value.and_then(|value| value.to_str()) {
            Some(value) if protected => {
                if !env
                    .iter()
                    .any(|(held_name, held)| command_name_matches(held_name, name) && held == value)
                {
                    bail!("model helper cannot replace captured credential or privacy inputs");
                }
            }
            Some(value) => {
                env.insert(name.to_string(), value.to_string());
            }
            None if command_name_matches(name, boundary) => {
                bail!("model helper cannot remove captured privacy authority");
            }
            None => remove_inputs(&mut env, &[name.to_string()]),
        }
    }
    // The Harn-owned stdin handoff installs the closed parent provider. Neither
    // this child nor its ordinary descendants need a durable store address.
    remove_inputs(
        &mut env,
        &[
            crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV.to_string(),
            harn_vm::secrets::SECRET_FILE_PATH_ENV.to_string(),
        ],
    );
    env.insert(
        crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV.to_string(),
        "env".to_string(),
    );
    let mut references = BTreeSet::new();
    for name in &credential_names {
        if let Some((_, value)) = env
            .iter()
            .find(|(held, _)| command_name_matches(held, name))
        {
            if let Some(id) = harn_vm::secrets::parse_secret_ref(value)? {
                references.insert(id);
            }
        }
    }
    Ok((env, references))
}

// Command removal/override spelling follows the native Command boundary.
// Launcher collision and provider/grant lookup remain Harn-owned.
fn command_name_matches(left: &str, right: &str) -> bool {
    if cfg!(windows) {
        left.eq_ignore_ascii_case(right)
    } else {
        left == right
    }
}

fn remove_inputs(env: &mut BTreeMap<String, String>, removed: &[String]) {
    env.retain(|name, _| {
        !removed
            .iter()
            .any(|target| command_name_matches(name, target))
    });
}

/// Ordinary helpers have no store authority. Connector operations preserve
/// only a store explicitly selected by their trusted caller, not the ambient
/// model credential policy or a missing value's default chain.
fn child_store_environment(
    env: &mut BTreeMap<String, String>,
    command: &Command,
    credentials: LaunchCredentials,
) -> Result<()> {
    if credentials == LaunchCredentials::Resolved {
        return Ok(());
    }
    let chain = crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV;
    let file = harn_vm::secrets::SECRET_FILE_PATH_ENV;
    let namespace = harn_vm::secrets::SECRET_NAMESPACE_ENV;
    remove_inputs(env, &[chain.into(), file.into(), namespace.into()]);
    if credentials == LaunchCredentials::Inherited {
        env.insert(chain.into(), "env".into());
        return Ok(());
    }
    if harn_vm::secrets::SecretChainPlan::configured()
        .excluded
        .iter()
        .any(|excluded| {
            matches!(
                excluded.reason,
                harn_vm::secrets::SecretProviderExclusion::ParentHandoff
            )
        })
    {
        bail!("connector store cannot replace closed parent authority");
    }
    let input = |requested: &str| {
        command
            .get_envs()
            .find_map(|(name, value)| {
                name.to_str()
                    .filter(|name| command_name_matches(name, requested))
                    .map(|_| value.and_then(|value| value.to_str()))
            })
            .flatten()
    };
    let selected = input(chain)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| anyhow!("connector store needs an explicit secret-provider chain"))?;
    let plan = harn_vm::secrets::SecretChainPlan::from_value(Some(selected));
    if plan.providers.is_empty() {
        bail!("connector store needs a nonempty secret-provider chain");
    }
    let selected_namespace = input(namespace)
        .filter(|value| !value.trim().is_empty())
        .unwrap_or(harn_vm::secrets::DEFAULT_SECRET_NAMESPACE);
    if plan.providers.as_slice() == ["file"] {
        let selected_file = input(file)
            .filter(|value| !value.is_empty())
            .ok_or_else(|| anyhow!("connector file store needs an explicit address"))?;
        // Harn validates the address without opening or reading the store.
        harn_vm::secrets::FileSecretProvider::new(selected_file)?;
        env.insert(file.into(), selected_file.into());
    } else {
        // Reuse the engine's explicit-chain constructor and Harn's plan. This
        // validates supported providers without a credential lookup.
        crate::provider_credentials::captured_operator_secret_chain(selected, selected_namespace)?;
    }
    env.insert(chain.into(), selected.into());
    env.insert(namespace.into(), selected_namespace.into());
    Ok(())
}

pub(super) fn environment(
    command: &Command,
    credentials: LaunchCredentials,
) -> Result<BTreeMap<String, String>> {
    if let Some(policy) = harn_vm::security::session_environment::current_session_environment() {
        let mut env = harn_vm::security::resolve_env(&policy, &|_| None, &|_, _| None)?;
        // A live session's policy stays authoritative, including in-process
        // grants. Independent title requests below are a different boundary.
        for (name, value) in command.get_envs() {
            let Some(name) = name.to_str() else { continue };
            match value.and_then(|value| value.to_str()) {
                Some(value)
                    if env.iter().any(|(held_name, held)| {
                        command_name_matches(held_name, name) && held == value
                    }) => {}
                Some(_) => bail!(
                    "contained child overrides an input outside its active session environment"
                ),
                None => {
                    remove_inputs(&mut env, &[name.to_string()]);
                }
            }
        }
        if credentials == LaunchCredentials::Resolved {
            for name in crate::provider_credentials::harn_provider_auth_env_keys() {
                if let Some((_, value)) = env
                    .iter()
                    .find(|(held_name, _)| command_name_matches(held_name, &name))
                {
                    if harn_vm::secrets::parse_secret_ref(value)?.is_some() {
                        // Harn's public resolver may fall back to ambient stores
                        // when no task-local provider is installed. This sync
                        // boundary cannot prove that provider, so refuse rather
                        // than borrow another run's credentials.
                        bail!("contained model child cannot resolve an active session credential reference without an explicit provider boundary");
                    }
                }
            }
        }
        child_store_environment(&mut env, command, credentials)?;
        return Ok(env);
    }

    let mut overrides = BTreeMap::new();
    let mut removed = Vec::new();
    // The driver already resolved trusted command overrides. Stage them in the
    // same boundary as exports/dotenv so none can add raw credentials later.
    for (name, value) in command.get_envs() {
        let Some(name) = name.to_str() else { continue };
        if let Some(value) = value.and_then(|value| value.to_str()) {
            overrides.insert(name.to_string(), value.to_string());
        } else {
            removed.push(name.to_string());
        }
    }
    let captured = LauncherEnvironment::capture()
        .with_overlay(overrides)
        .launch(EnvironmentPolicyKind::Inherited, Vec::new())?;
    let mut snapshot = crate::provider_credentials::captured_host_inputs(&captured)?;
    remove_inputs(&mut snapshot, &removed);
    let root = command
        .get_current_dir()
        .map(std::path::Path::to_path_buf)
        .unwrap_or(std::env::current_dir()?);
    // Ordinary children only project withheld inputs. They must not open a
    // model credential backend merely to run a local status/read operation.
    let config = match credentials {
        LaunchCredentials::Inherited | LaunchCredentials::ConnectorStore => {
            crate::EngineConfig::default().without_provider_credentials()
        }
        LaunchCredentials::Resolved => crate::EngineConfig::default(),
    };
    let launch = crate::PreparedEngineLaunch::capture_child_inputs(&config, &root, snapshot)?;
    let policy = launch
        .launcher
        .launch(EnvironmentPolicyKind::Inherited, Vec::new())?;
    let mut env = harn_vm::security::resolve_env(&policy, &|_| None, &|_, _| None)?;
    if credentials == LaunchCredentials::Resolved {
        let mut overlay = BTreeMap::new();
        let mut durable_reference = false;
        for name in harn_vm::security::environment_policy::provider_credential_env_names() {
            if removed
                .iter()
                .any(|target| command_name_matches(&name, target))
            {
                continue;
            }
            let Some(value) =
                harn_vm::security::lookup_env(&policy, &name, &|_| None, &|_, _| None)?
            else {
                continue;
            };
            if harn_vm::secrets::parse_secret_ref(&value)?.is_none() {
                overlay.insert(name, value);
                continue;
            }
            let resolved = harn_vm::secrets::with_active_secret_provider(
                launch.provider_credentials.clone(),
                async { harn_vm::secrets::resolve_secret_ref_to_string(&value) },
            )
            .now_or_never()
            .ok_or_else(|| anyhow!("contained child credential resolution did not settle"))?;
            match resolved {
                Ok(Some(value)) => {
                    overlay.insert(name, value);
                }
                Ok(None) => {}
                Err(error) if error.is_not_found() => {
                    durable_reference = true;
                    overlay.insert(name, value);
                }
                Err(error) => return Err(error.into()),
            }
        }
        if !durable_reference {
            overlay.insert(
                crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV.to_string(),
                "env".to_string(),
            );
        }
        // A model child is explicitly allowed these captured provider inputs.
        // Inherited children remain credential-free; merely overlaying their
        // snapshot would not authorize exposure through Harn's child boundary.
        let grants = overlay
            .keys()
            .map(|name| crate::run_authority::session_grant_spec(name, &[]))
            .collect();
        let resolved = launch
            .launcher
            .with_overlay(overlay)
            .launch(EnvironmentPolicyKind::Granted, grants)?;
        env.extend(resolved.env_exposure(&|_, _| None)?);
    }
    // Explicit Command removals also withhold project fallback values and
    // host-selected store controls; preparation cannot undo that command intent.
    remove_inputs(&mut env, &removed);
    child_store_environment(&mut env, command, credentials)?;
    Ok(env)
}
