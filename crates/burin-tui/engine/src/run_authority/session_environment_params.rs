//! Typed launch declarations for new and restored runnable ACP sessions.

use super::{session_grant_spec, DeclaredSessionEnvironment};
use anyhow::{anyhow, Result};
use harn_serve::adapters::acp::AcpSessionEnvironmentConfig;
use serde_json::Value;
use std::collections::BTreeSet;

pub(super) fn provider_base_url(
    provider: &harn_vm::llm_config::ProviderDef,
    launcher: &harn_vm::security::LauncherEnvironment,
) -> Result<String> {
    // Harn owns endpoint precedence. Preparation supplies the same captured
    // inputs as launch without exporting project values into the process or
    // keeping this temporary scope around the later compiler probes.
    let _scope = harn_vm::security::session_environment::declare_session_environment_if_absent(
        launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )?,
    );
    Ok(harn_vm::llm_config::resolve_base_url(provider))
}

pub(crate) fn declared_session_environment_with_launcher(
    admitted_environment: &[String],
    in_process: &[String],
    launcher: &harn_vm::security::LauncherEnvironment,
    github_login: Option<&crate::provider_credentials::GithubCliLogin>,
) -> Result<DeclaredSessionEnvironment> {
    let mut granted = Vec::new();
    let mut granted_in_process = Vec::new();
    let mut absent = Vec::new();
    let mut specs = Vec::new();
    let mut seen = BTreeSet::new();
    let boundary_key = burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV;
    for name in admitted_environment {
        if name == boundary_key || name == crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV {
            // Project/env values cannot replace the machine's saved ceiling,
            // and the children's secret chain is stated below, not inherited.
            continue;
        }
        if !seen.insert(name.clone()) {
            continue;
        }
        let spec = session_grant_spec(name, in_process);
        // The captured launcher's owner resolves names and optional absence,
        // including Windows casing, without another ambient environment read.
        match launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Granted,
            vec![spec.clone()],
        ) {
            Ok(_) => {}
            Err(harn_vm::security::EnvironmentPolicyError::MissingEnv { .. }) => {
                absent.push(name.clone());
                continue;
            }
            Err(error) => return Err(error.into()),
        }
        if spec.expose_to == harn_vm::security::GrantAudience::InProcess {
            granted_in_process.push(name.clone());
        }
        specs.push(spec);
        granted.push(name.clone());
    }
    // Not on the declared list: the block's names depend on its own count, and
    // admitting it is a decision about its keys rather than about fixed names.
    let (signing_grants, git_signing) = super::git_signing::signing_override_grants(launcher)?;
    for spec in signing_grants {
        if seen.insert(spec.name.clone()) {
            granted.push(spec.name.clone());
            specs.push(spec);
        }
    }
    specs.push(crate::inference_privacy::session_grant()?);
    granted.push(boundary_key.to_string());
    granted_in_process.push(boundary_key.to_string());
    specs.push(crate::provider_credentials::child_secret_chain_grant());
    granted.push(crate::provider_credentials::SECRET_PROVIDER_CHAIN_ENV.to_string());
    // The host's gh login reaches `gh` alone. A session that already hands
    // every child a GH_TOKEN (an operator who exported one) has nothing to add.
    let exposed = crate::provider_credentials::GITHUB_LOGIN_ENV;
    if !granted.iter().any(|name| name == exposed) {
        specs.extend(github_login.and_then(|login| login.grant()));
    }
    granted.sort();
    granted_in_process.sort();
    absent.sort();
    let policy = harn_serve::adapters::acp::AcpSessionEnvironmentConfig {
        kind: harn_vm::security::EnvironmentPolicyKind::Granted,
        grants: specs,
    };
    // Launched here only to census what Harn will compose; the session Harn
    // runs is the one IT launches from the same declaration on `session/new`.
    // Asking the owner's own resolver is what keeps this report from becoming
    // a second, drifting copy of the rule.
    let previewed = launcher
        .launch(policy.kind, policy.grants.clone())
        .map_err(|error| anyhow!("declared environment policy failed to launch: {error}"))?;
    // Session-wide grants are snapshot-backed env or non-secret literal
    // policy, and the gh login is command-bound, so this census of what every
    // child holds never materializes a secret.
    let resolved = harn_vm::security::resolve_env(&previewed, &|_| None, &|_, _| None)
        .map_err(|error| anyhow!("declared environment policy failed to resolve: {error}"))?;
    let mut dropped: Vec<String> = launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )?
        .admitted_environment_names()
        .into_iter()
        .filter(|name| !resolved.contains_key(name))
        .collect();
    dropped.sort();
    dropped.dedup();
    let admitted: Vec<String> = resolved.keys().cloned().collect();
    Ok(DeclaredSessionEnvironment {
        policy,
        granted,
        granted_in_process,
        absent,
        admitted,
        dropped,
        child_environment: resolved.into_iter().collect(),
        git_signing,
    })
}

/// The terminal's operator-shell policy, declared explicitly at launch and
/// restore. Omission is never an inherited-policy fallback.
pub fn inherited_session_environment() -> AcpSessionEnvironmentConfig {
    AcpSessionEnvironmentConfig {
        kind: harn_vm::security::EnvironmentPolicyKind::Inherited,
        grants: Vec::new(),
    }
}

/// Serialize Harn's own policy type onto the standard ACP new-session request.
pub fn session_new_params_with_environment(
    cwd: &str,
    policy: &AcpSessionEnvironmentConfig,
) -> Value {
    session_params_with_environment(burin_tui_protocol::session_new_params(cwd), policy)
}

/// Cold restore admits a new runtime; durable history is not credential
/// authority. Project the host's explicit declaration onto the Load request.
pub fn session_load_params_with_environment(
    session_id: &str,
    cwd: &str,
    policy: &AcpSessionEnvironmentConfig,
) -> Value {
    session_params_with_environment(
        burin_tui_protocol::session_load_params(session_id, cwd),
        policy,
    )
}

fn session_params_with_environment(
    mut params: Value,
    policy: &AcpSessionEnvironmentConfig,
) -> Value {
    params["environmentPolicy"] =
        serde_json::to_value(policy).expect("session environment policy must serialize");
    params
}
