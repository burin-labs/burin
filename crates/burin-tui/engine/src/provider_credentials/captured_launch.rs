//! Per-run credential projection from trusted, immutable launch inputs.

use super::*;
use harn_vm::security::{EnvironmentPolicyKind, LauncherEnvironment};

pub(crate) struct CapturedCredentialProjection {
    pub launcher: LauncherEnvironment,
    pub provider: Option<SessionProviderCredentials>,
}

/// Read the trusted host capture, before Harn's child projection withholds
/// credentials and in-process SDK inputs.
pub(crate) fn captured_host_inputs(
    captured: &harn_vm::security::SessionEnvironment,
) -> Result<BTreeMap<String, String>> {
    let mut snapshot = BTreeMap::new();
    for name in captured.admitted_environment_names() {
        if let Some(value) =
            harn_vm::security::lookup_env(captured, &name, &|_| None, &|_, _| None)?
        {
            snapshot.insert(name, value);
        }
    }
    Ok(snapshot)
}

pub(crate) fn project_captured_credentials(
    launcher: LauncherEnvironment,
    interactivity: crate::EngineInteractivity,
    enabled: bool,
) -> Result<CapturedCredentialProjection> {
    let captured = launcher.launch(EnvironmentPolicyKind::Inherited, Vec::new())?;
    let read = |name: &str| harn_vm::security::lookup_env(&captured, name, &|_| None, &|_, _| None);
    let mut snapshot = captured_host_inputs(&captured)?;
    let auth_names = harn_provider_auth_env_keys();
    let mut replacements = BTreeMap::new();
    let mut memory = MemorySecretProvider::new("burin-session");
    let mut staged = 0usize;
    let mut captured_auth_refs = BTreeSet::new();
    let requested = read(SECRET_PROVIDER_CHAIN_ENV)?.unwrap_or_default();
    let namespace = read(SECRET_NAMESPACE_ENV)?
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| harn_vm::secrets::DEFAULT_SECRET_NAMESPACE.to_string());
    if enabled && has_received_parent_store() {
        // Received authority dominates operator backends and captured raw keys.
        // Only references may reach the closed provider; no new keys are staged.
        for name in &auth_names {
            if let Some(value) = read(name)? {
                if value.trim().starts_with(SECRET_REF_SCHEME) {
                    harn_vm::secrets::parse_secret_ref(value.trim())?;
                } else {
                    replacements.insert(name.clone(), String::new());
                }
            }
        }
        snapshot.retain(|name, _| !is_secret_payload(name));
        return Ok(CapturedCredentialProjection {
            launcher: LauncherEnvironment::from_snapshot(snapshot).with_overlay(replacements),
            provider: Some(Arc::new(harn_vm::secrets::configured_default_chain(
                &namespace,
            )?)),
        });
    }
    let saved = if enabled && requested.trim().is_empty() {
        super::saved_store::capture(&snapshot, &auth_names, &mut replacements)
    } else {
        None
    };
    for name in &auth_names {
        if !enabled {
            replacements.insert(name.clone(), String::new());
            continue;
        }
        let value = read(name)?;
        let value = value.as_deref().map(str::trim).unwrap_or_default();
        if value.is_empty() {
            continue;
        }
        if !value.starts_with(SECRET_REF_SCHEME) {
            memory.insert(secret_id_for(name), value);
            staged += 1;
            replacements.insert(name.clone(), reference_for(name));
        } else if let Some(id) = harn_vm::secrets::parse_secret_ref(value)? {
            captured_auth_refs.insert(id.clone());
            let payload = EnvSecretProvider::new(&id.namespace).env_var_name(&id);
            let payload = if chain_names_env(&requested) {
                read(&payload)?.filter(|value| !value.trim().is_empty())
            } else {
                None
            };
            if let Some(payload) = payload {
                memory.insert(id, payload.trim());
                staged += 1;
            }
        }
    }
    // Payloads reach the per-run memory provider, never the VM launcher or a
    // tool child. Preserve only the two existing secret-chain control inputs.
    snapshot.retain(|name, _| !is_secret_payload(name));
    let launcher = LauncherEnvironment::from_snapshot(snapshot).with_overlay(replacements);
    if !enabled {
        return Ok(CapturedCredentialProjection {
            launcher,
            provider: None,
        });
    }
    let mut layers: Vec<Arc<dyn SecretProvider>> = Vec::new();
    let memory = Arc::new(memory);
    if staged > 0 {
        layers.push(Arc::clone(&memory) as Arc<dyn SecretProvider>);
    }
    let selected = select_secret_backend(
        &requested,
        interactivity,
        staged,
        burin_tui_host::harn_secret_store_access(),
    )?;
    let mut controls = BTreeMap::new();
    match selected {
        SessionSecretBackend::MemoryOnly { ambient_chain } => {
            controls.insert(
                SECRET_PROVIDER_CHAIN_ENV.to_string(),
                ambient_chain.to_string(),
            );
        }
        SessionSecretBackend::Configured {
            chain,
            file_path,
            fallback,
        } => {
            controls.insert(SECRET_PROVIDER_CHAIN_ENV.to_string(), chain.clone());
            if let Some(path) = file_path {
                controls.insert(
                    harn_vm::secrets::SECRET_FILE_PATH_ENV.to_string(),
                    path.to_string_lossy().into_owned(),
                );
                layers.push(Arc::new(harn_vm::secrets::FileSecretProvider::new(path)?));
            } else if fallback == Some("keyring") {
                layers.push(Arc::new(harn_vm::secrets::KeyringSecretProvider::new(
                    namespace.clone(),
                )));
            } else {
                let chain = captured_secret_chain(&requested, &namespace)
                    .context("configure the requested Harn secret chain")?;
                layers.push(Arc::new(super::captured_env::bind_auth_references(
                    chain,
                    captured_auth_refs,
                    Arc::clone(&memory),
                )));
            }
        }
    }
    Ok(CapturedCredentialProjection {
        launcher: launcher.with_overlay(controls),
        provider: Some(super::saved_store::bind(session_provider(layers), saved)),
    })
}

/// Harn owns the plan and its exclusions; construct its ordered providers from
/// the captured request without consulting process policy again. File access
/// remains the host's permitted path and is handled by the selected backend.
pub(super) fn captured_secret_chain(
    requested: &str,
    namespace: &str,
) -> std::result::Result<ChainSecretProvider, harn_vm::secrets::SecretError> {
    if has_received_parent_store() {
        // A received parent store is closed authority, not an operator chain.
        return harn_vm::secrets::configured_default_chain(namespace);
    }
    captured_operator_secret_chain(requested, namespace)
}

/// Construct only an explicit operator chain, without consulting ambient or
/// received-parent policy. Construction does not read any credential.
pub(crate) fn captured_operator_secret_chain(
    requested: &str,
    namespace: &str,
) -> std::result::Result<ChainSecretProvider, harn_vm::secrets::SecretError> {
    use harn_vm::secrets::{SecretChainPlan, SecretError};
    let plan = SecretChainPlan::from_value(Some(requested));
    let mut providers: Vec<Arc<dyn SecretProvider>> = Vec::new();
    for name in &plan.providers {
        match name.as_str() {
            "env" => providers.push(Arc::new(EnvSecretProvider::new(namespace))),
            "keyring" => providers.push(Arc::new(harn_vm::secrets::KeyringSecretProvider::new(namespace))),
            other => return Err(SecretError::InvalidConfig(format!(
                "unsupported secret provider '{other}' in {SECRET_PROVIDER_CHAIN_ENV}; expected a comma-separated list of env,keyring,file"
            ))),
        }
    }
    Ok(ChainSecretProvider::new(namespace, providers).with_excluded(plan.excluded))
}

fn has_received_parent_store() -> bool {
    harn_vm::secrets::SecretChainPlan::configured()
        .excluded
        .iter()
        .any(|excluded| {
            matches!(
                excluded.reason,
                harn_vm::secrets::SecretProviderExclusion::ParentHandoff
            )
        })
}
