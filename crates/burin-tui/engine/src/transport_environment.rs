use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

use harn_vm::security::{LauncherEnvironment, SessionEnvironment};

/// Trusted inputs and their per-run credential provider. Neither is a record.
#[derive(Clone)]
pub struct PreparedEngineLaunch {
    pub(crate) project_root: std::path::PathBuf,
    pub(crate) launcher: LauncherEnvironment,
    pub(crate) provider_credentials:
        Option<crate::provider_credentials::SessionProviderCredentials>,
    /// The host's gh login for this engine's sessions. Absent when provider
    /// credentials are disabled, so a deterministic run never asks the host.
    pub(crate) github_login: Option<Arc<crate::provider_credentials::GithubCliLogin>>,
}

pub struct CapturedRuntimeRoots {
    pub state_dir: Option<std::ffi::OsString>,
    pub run_dir: Option<std::ffi::OsString>,
    pub harness: Option<String>,
}

/// Late values selected by the host's runtime/path owners. This projection
/// cannot replace captured provider, credential, SDK, workspace or replay inputs.
pub struct EngineRuntimeProjection {
    pub state_dir: std::path::PathBuf,
    pub run_dir: Option<std::path::PathBuf>,
    pub harness: String,
    pub command_steering_mode: String,
}

impl PreparedEngineLaunch {
    pub(crate) fn capture(
        config: &crate::EngineConfig,
        project_root: &Path,
    ) -> anyhow::Result<Self> {
        Self::from_launcher(
            config,
            project_root,
            launcher_environment(config, project_root)?,
        )
    }

    pub(crate) fn capture_child_inputs(
        config: &crate::EngineConfig,
        project_root: &Path,
        snapshot: BTreeMap<String, String>,
    ) -> anyhow::Result<Self> {
        Self::from_launcher(
            config,
            project_root,
            launcher_environment_from_snapshot(config, project_root, snapshot)?,
        )
    }

    pub(crate) fn capture_for_provider(
        config: &crate::EngineConfig,
        project_root: &Path,
        provider: &str,
    ) -> anyhow::Result<Self> {
        let launcher =
            launcher_environment(config, project_root)?.with_overlay(BTreeMap::from([(
                "HARN_LLM_PROVIDER".to_string(),
                provider.to_string(),
            )]));
        Self::from_launcher(config, project_root, launcher)
    }

    pub(crate) fn from_launcher(
        config: &crate::EngineConfig,
        project_root: &Path,
        launcher: LauncherEnvironment,
    ) -> anyhow::Result<Self> {
        let brokered =
            config.resolved_provider_credential_mode() == crate::ProviderCredentialMode::Brokered;
        let projected = crate::provider_credentials::project_captured_credentials(
            launcher,
            config.interactivity,
            brokered,
        )?;
        // Consent is given at a prompt a person answered, so only a surface with
        // a person holds it. A headless or eval run keeps its own scrubbed path.
        let interactive = config.interactivity == crate::EngineInteractivity::Interactive;
        let github_login = (brokered && interactive).then(|| {
            crate::provider_credentials::GithubCliLogin::new(
                projected.launcher.clone(),
                project_root,
                config.extra_trusted_github_cli_directory.clone(),
            )
        });
        let provider_credentials = match &github_login {
            Some(login) => Some(crate::provider_credentials::with_github_cli_login(
                projected.provider,
                Arc::clone(login),
            )),
            None => projected.provider,
        };
        Ok(Self {
            project_root: project_root.to_path_buf(),
            launcher: projected.launcher,
            provider_credentials,
            github_login,
        })
    }

    /// Resolve explicit private sources and withhold them from ordinary grants.
    pub async fn with_session_inputs(
        mut self,
        inputs: &burin_tui_host::session_inputs::SessionInputManager,
        configuration: &Path,
        now_ms: u64,
    ) -> anyhow::Result<Self> {
        let captured = self.launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )?;
        let read = |name: &str| {
            harn_vm::security::lookup_env(&captured, name, &|_| None, &|_, _| None)
                .ok()
                .flatten()
        };
        let mut sources = inputs
            .configure_from_file(configuration, now_ms, |name| {
                let value = read(&name);
                let provider = self.provider_credentials.clone();
                async move {
                    let mut value = zeroize::Zeroizing::new(value?);
                    if let Some(id) = harn_vm::secrets::parse_secret_ref(&value).ok()? {
                        provider?.get(&id).await.ok()?.with_exposed(|bytes| {
                            std::str::from_utf8(bytes).ok().map(str::to_owned)
                        })
                    } else {
                        Some(std::mem::take(&mut *value))
                    }
                }
            })
            .await?;
        // Provider authentication keeps its opaque, in-process reference.
        // Every other explicit source is withheld from ordinary tool grants.
        let auth_names = crate::provider_credentials::harn_provider_auth_env_keys();
        sources.retain(|name| {
            !auth_names.contains(name)
                || !read(name).is_some_and(|value| {
                    matches!(harn_vm::secrets::parse_secret_ref(&value), Ok(Some(_)))
                })
        });
        self.launcher = self.launcher.without_names(&sources);
        Ok(self)
    }

    /// Project late, host-owned runtime values onto these captured inputs.
    pub fn with_runtime_projection(mut self, projection: EngineRuntimeProjection) -> Self {
        let mut overlay = BTreeMap::from([
            (
                "HARN_STATE_DIR".to_string(),
                projection.state_dir.to_string_lossy().into_owned(),
            ),
            ("HARN_HARNESS".to_string(), projection.harness),
            (
                "BURIN_COMMAND_STEERING_MODE".to_string(),
                projection.command_steering_mode,
            ),
        ]);
        if let Some(run_dir) = projection.run_dir {
            overlay.insert(
                "HARN_RUN_DIR".to_string(),
                run_dir.to_string_lossy().into_owned(),
            );
        }
        self.launcher = self.launcher.with_overlay(overlay);
        self
    }

    pub fn runtime_roots(&self) -> anyhow::Result<CapturedRuntimeRoots> {
        let captured = self.launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )?;
        let read = |name| harn_vm::security::lookup_env(&captured, name, &|_| None, &|_, _| None);
        Ok(CapturedRuntimeRoots {
            state_dir: read("HARN_STATE_DIR")?.map(Into::into),
            run_dir: read("HARN_RUN_DIR")?.map(Into::into),
            harness: read("HARN_HARNESS")?,
        })
    }

    pub(crate) fn neutralise_compiler_wrapper(mut self) -> Self {
        let overlay = crate::compiler_wrapper::WRAPPER_DISABLE_ENV
            .into_iter()
            .map(|name| (name.to_string(), String::new()))
            .collect();
        self.launcher = self.launcher.with_overlay(overlay);
        self
    }

    /// The Git limits of a folder that is not trusted reach every child,
    /// whatever else the session declares.
    fn git_limit_names(&self) -> anyhow::Result<Vec<String>> {
        use burin_tui_util::project_git;
        if captured_value(&self.launcher, project_git::READ_ONLY_VARIABLE)?.is_none() {
            return Ok(Vec::new());
        }
        let count = captured_value(&self.launcher, "GIT_CONFIG_COUNT")?;
        Ok(project_git::limit_names(project_git::setting_count(
            count.as_deref(),
        )))
    }

    pub fn declared_session_environment(
        &self,
        admitted: &[String],
        in_process: &[String],
    ) -> anyhow::Result<crate::run_authority::DeclaredSessionEnvironment> {
        let mut admitted = admitted.to_vec();
        admitted.extend(self.git_limit_names()?);
        crate::run_authority::declared_session_environment_with_launcher(
            &admitted,
            in_process,
            &self.launcher,
            self.github_login.as_deref(),
        )
    }

    /// The operator's own environment as a granted policy: every captured
    /// launcher name reaches the session's children as before, provider
    /// credentials stay in-process, and the host's gh login reaches `gh`
    /// alone. Harn accepts grants only on a granted policy, so this is how
    /// an interactive surface carries a command-bound grant at all.
    pub fn operator_session_environment(
        &self,
    ) -> anyhow::Result<crate::run_authority::DeclaredSessionEnvironment> {
        let admitted = self
            .launcher
            .launch(
                harn_vm::security::EnvironmentPolicyKind::Inherited,
                Vec::new(),
            )?
            .admitted_environment_names()
            .into_iter()
            .collect::<Vec<_>>();
        let in_process: Vec<String> = crate::provider_credentials::harn_provider_auth_env_keys()
            .into_iter()
            .collect();
        self.declared_session_environment(&admitted, &in_process)
    }
}

/// Capture one engine's trusted inputs before its thread starts. Workspace,
/// replay, and SDK inputs never become process-global lifetime guards.
pub(crate) fn launcher_environment(
    config: &crate::EngineConfig,
    project_root: &Path,
) -> anyhow::Result<LauncherEnvironment> {
    launcher_environment_from_capture(config, project_root, LauncherEnvironment::capture())
}

fn captured_value(launcher: &LauncherEnvironment, name: &str) -> anyhow::Result<Option<String>> {
    let captured = launcher.launch(
        harn_vm::security::EnvironmentPolicyKind::Inherited,
        Vec::new(),
    )?;
    Ok(harn_vm::security::lookup_env(
        &captured,
        name,
        &|_| None,
        &|_, _| None,
    )?)
}

fn launcher_environment_from_snapshot(
    config: &crate::EngineConfig,
    project_root: &Path,
    snapshot: BTreeMap<String, String>,
) -> anyhow::Result<LauncherEnvironment> {
    launcher_environment_from_capture(
        config,
        project_root,
        LauncherEnvironment::from_snapshot(snapshot),
    )
}

fn launcher_environment_from_capture(
    config: &crate::EngineConfig,
    project_root: &Path,
    launcher: LauncherEnvironment,
) -> anyhow::Result<LauncherEnvironment> {
    let mut overlay = grant_launch_overlay(&config.sandbox);
    // Only an interactive session hands its children the person's own Git
    // settings, so only there are the limits added after them.
    let interactive = config.interactivity == crate::EngineInteractivity::Interactive;
    let captured = launcher.launch(
        harn_vm::security::EnvironmentPolicyKind::Inherited,
        Vec::new(),
    )?;
    overlay.extend(burin_tui_util::project_git::session_limits(
        project_root,
        |name| {
            interactive
                .then(|| harn_vm::security::lookup_env(&captured, name, &|_| None, &|_, _| None))?
                .ok()?
        },
    ));
    if let Some(path) = config.llm_mock.read_only_roots().first() {
        overlay.insert(
            crate::llm_mock::REPLAY_PATH_ENV.to_string(),
            path.to_string_lossy().into_owned(),
        );
    }
    let launcher = provider_launcher_environment(
        project_root,
        launcher,
        config.resolved_provider_credential_mode() == crate::ProviderCredentialMode::Brokered,
    )?;
    Ok(launcher.with_overlay(overlay))
}

/// The launcher variables a confined run's grants name, set to the granted
/// directories (`SandboxConfig::grant_environment`). Harn keeps a launcher
/// cache variable that points under a granted write root and relocates any
/// other, so the tool uses the directory the grant opened. An unconfined run
/// gets nothing here: its children already see the operator's own values.
pub(crate) fn grant_launch_overlay(sandbox: &crate::SandboxConfig) -> BTreeMap<String, String> {
    if sandbox.profile.confines() {
        sandbox.grant_environment.clone()
    } else {
        BTreeMap::new()
    }
}

/// The provider inputs shared by early validation and the eventual engine launch.
pub(crate) fn provider_launcher_environment(
    project_root: &Path,
    launcher: LauncherEnvironment,
    brokered: bool,
) -> anyhow::Result<LauncherEnvironment> {
    let mut provider_environment = if brokered {
        crate::provider_credentials::sdk_credential_environment(project_root)
    } else {
        BTreeMap::new()
    };
    // The existing credential precedence treats a blank export as absent.
    // Ask Harn to match each captured name, including Windows casing, rather
    // than rereading ambient values or duplicating its normalization.
    for name in provider_environment.keys().cloned().collect::<Vec<_>>() {
        let spec = crate::run_authority::session_grant_spec(&name, std::slice::from_ref(&name));
        match launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Granted,
            vec![spec],
        ) {
            Ok(session) => {
                if session
                    .env_exposure_for(&name, &|_, _| None)?
                    .is_some_and(|value| !value.trim().is_empty())
                {
                    provider_environment.remove(&name);
                }
            }
            Err(harn_vm::security::EnvironmentPolicyError::MissingEnv { .. }) => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(launcher
        .with_overlay(provider_environment)
        .with_overlay(BTreeMap::from([(
            "HARN_PROJECT_ROOT".to_string(),
            project_root.to_string_lossy().into_owned(),
        )])))
}

/// What environment this engine's tool subprocesses run under.
///
/// A surface states one rather than leaving it to whatever the pinned Harn
/// revision defaults to. Omission being load-bearing is the shape of bc#8690,
/// and the point of naming the choice is that it stops being a default.
#[derive(Clone, Debug)]
pub enum SessionEnvironmentDeclaration {
    /// Children see the engine's whole captured launcher environment, named
    /// grant by grant ([`PreparedEngineLaunch::operator_session_environment`]).
    /// The interactive surfaces choose this on purpose: an operator
    /// driving their own editor expects the agent to see the toolchain their
    /// shell exposes, and that environment is the operator's own, not an
    /// unrelated service's. Declared as a granted policy rather than an
    /// inherited one so the host's gh login can reach `gh` and nothing else.
    Operator,
    /// Children see Harn's own environment allowlist plus exactly the
    /// `admitted` names outside `in_process`, and nothing else. The headless
    /// agent chooses this: the process that executes model-authored tool
    /// calls has no business holding credentials for services the task never
    /// named, and the provider credentials in `in_process` reach only the
    /// run's own model calls (bc#9611).
    Granted {
        admitted: Vec<String>,
        in_process: Vec<String>,
    },
}

impl SessionEnvironmentDeclaration {
    /// Resolve before spawning the engine thread, against its captured launcher.
    ///
    /// A failure to launch the policy is fatal to the run rather than
    /// downgraded: continuing would hand the child the whole environment
    /// while the run's records still claimed it was scrubbed, which is the
    /// one outcome worse than not scrubbing at all.
    pub(super) fn resolve(
        self,
        launch: &PreparedEngineLaunch,
    ) -> anyhow::Result<(
        SessionEnvironment,
        harn_serve::adapters::acp::AcpSessionEnvironmentConfig,
    )> {
        let declaration = match self {
            Self::Operator => launch.operator_session_environment()?,
            Self::Granted {
                admitted,
                in_process,
            } => launch.declared_session_environment(&admitted, &in_process)?,
        };
        let environment = launch
            .launcher
            .launch(declaration.policy.kind, declaration.policy.grants.clone())?;
        Ok((environment, declaration.policy))
    }
}

#[cfg(test)]
#[path = "transport_environment_tests.rs"]
mod tests;
