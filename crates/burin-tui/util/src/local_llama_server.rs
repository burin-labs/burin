//! Shared local llama.cpp server helpers.
//!
//! Headless eval runs use these helpers as a strict preflight: if the caller
//! selected a `llamacpp` model, the requested server must be reachable unless
//! auto-start was explicitly enabled. The interactive TUI uses the same status
//! and launcher contract for `/llama-server`, so local-model behavior stays
//! consistent across modes.

use std::io::{ErrorKind, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::model_catalog::ProviderCatalog;
use crate::text::strip_ansi;

/// Catalog provider id for the llama.cpp OpenAI-compatible route.
pub const LLAMACPP_PROVIDER: &str = "llamacpp";
/// Catalog provider id for Burin's generic local OpenAI-compatible route.
pub const LOCAL_PROVIDER: &str = "local";
/// Catalog provider id for vLLM OpenAI-compatible routes.
pub const VLLM_PROVIDER: &str = "vllm";
/// Catalog provider id for MLX OpenAI-compatible routes.
pub const MLX_PROVIDER: &str = "mlx";
/// Catalog provider id for Ollama's OpenAI-compatible route.
pub const OLLAMA_PROVIDER: &str = "ollama";
/// Env var that opts into auto-starting llama-server in headless runs.
pub const AUTO_START_ENV: &str = "BURIN_AUTO_START_LLAMACPP";
/// Env var that overrides the llama.cpp base URL.
pub const BASE_URL_ENV: &str = "LLAMACPP_BASE_URL";
/// Env var that opts into a LAN llama.cpp endpoint when localhost is down.
pub const REMOTE_BASE_URL_ENV: &str = "LLAMACPP_REMOTE_BASE_URL";
/// Env var that overrides the generic local OpenAI-compatible base URL.
pub const LOCAL_BASE_URL_ENV: &str = "LOCAL_LLM_BASE_URL";
/// Env var that overrides the vLLM OpenAI-compatible base URL.
pub const VLLM_BASE_URL_ENV: &str = "VLLM_BASE_URL";
/// Env var that overrides the MLX OpenAI-compatible base URL.
pub const MLX_BASE_URL_ENV: &str = "MLX_BASE_URL";
/// Env var that overrides Ollama's base URL.
pub const OLLAMA_BASE_URL_ENV: &str = "OLLAMA_HOST";
/// Env var that overrides the launcher script used by command surfaces.
pub const LAUNCHER_ENV: &str = "BURIN_LLAMA_SERVER_LAUNCHER";
/// Default llama-server endpoint (matches `scripts/local-llama-qwen36.sh`).
pub const DEFAULT_BASE_URL: &str = "http://127.0.0.1:8001";
/// Default generic local OpenAI-compatible endpoint.
pub const LOCAL_DEFAULT_BASE_URL: &str = "http://localhost:8000";
/// Default MLX endpoint.
pub const MLX_DEFAULT_BASE_URL: &str = "http://localhost:8002";
/// Default Ollama endpoint.
pub const OLLAMA_DEFAULT_BASE_URL: &str = "http://127.0.0.1:11434";
/// Launcher script, relative to the repo root.
pub const LAUNCHER: &str = "scripts/local-llama-qwen36.sh";

/// How long to wait for a single TCP connect attempt.
const PROBE_TIMEOUT: Duration = Duration::from_millis(750);
/// Marks a probe error as "the sandbox refused the socket", not "nothing is
/// listening". Carried in the error string because the probe's `Result<_,
/// String>` contract is shared with several callers that only forward text.
const PROBE_DENIED_PREFIX: &str = "denied ";
/// Maximum bytes read from a local `/v1/models` response.
const MODELS_RESPONSE_LIMIT: u64 = 256 * 1024;
/// How long to wait for the server to come up after an opted-in auto-start.
const READY_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, PartialEq, Eq)]
enum LocalHttpProbeError {
    NameResolution(String),
    Connection(String),
    Denied(String),
    Exchange(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct LocalProviderProfile {
    provider: String,
    display_name: String,
    default_base_url: String,
    base_url_env: String,
    remote_base_url_env: Option<String>,
    default_port: u16,
}

/// A local provider endpoint that passed model-aware readiness.
///
/// The endpoint is resolved once per preflight so callers can both report the
/// route and make a routing decision without issuing a second `/v1/models`
/// request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalProviderReadiness {
    pub provider: String,
    pub display_name: String,
    pub base_url: String,
    pub fallback_env: Option<String>,
}

/// What the local-endpoint check actually established.
///
/// The three states are deliberately distinct rather than an `Option`, because
/// "nothing to check" and "could not check" are not the same claim and a caller
/// that collapses them will report an unverified endpoint as a verified one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocalEndpointCheck {
    /// A hosted provider: there is no local endpoint, and the credential and
    /// task checks belong to Harn.
    NotApplicable,
    /// The named endpoint answered `/v1/models` and serves the resolved model.
    Verified(LocalProviderReadiness),
    /// The check could not run. Carries the reason so it can be SHOWN — a
    /// silent skip reads exactly like a pass.
    Skipped { reason: String },
}

impl LocalEndpointCheck {
    /// The verified endpoint, if one was actually verified. Named for the only
    /// variant that asserts anything, so a caller cannot reach for it and get a
    /// skip by accident.
    pub fn into_verified(self) -> Option<LocalProviderReadiness> {
        match self {
            Self::Verified(readiness) => Some(readiness),
            Self::NotApplicable | Self::Skipped { .. } => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LlamaServerStatus {
    pub base_url: String,
    pub reachable: bool,
    pub launcher_path: PathBuf,
    pub launcher_exists: bool,
    pub auto_start_enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LauncherRun {
    pub action: String,
    pub status_code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// Resolve the effective llama.cpp base URL from the environment.
pub fn base_url(environment: &dyn Fn(&str) -> Option<String>) -> String {
    environment(BASE_URL_ENV)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_BASE_URL.to_string())
}

/// Whether headless runs may auto-start llama-server. Opt-in only, the same
/// default as the Swift IDE (`LlamaServerPreflight.shouldAutoStart`); the
/// shared declaration is the `BURIN_AUTO_START_LLAMACPP` entry in
/// `Sources/BurinCore/Resources/environment-registry.json` (bc#6475).
pub fn should_auto_start(environment: &dyn Fn(&str) -> Option<String>) -> bool {
    matches!(
        environment(AUTO_START_ENV)
            .map(|value| value.trim().to_ascii_lowercase())
            .as_deref(),
        Some("1" | "true" | "yes" | "on")
    )
}

/// Parse `host`/`port` out of a base URL like `http://127.0.0.1:8001`.
/// Defaults to port 8001 when no explicit port is present.
pub fn host_port(base_url: &str) -> Option<(String, u16)> {
    crate::local_endpoint::host_port(base_url, 8001)
}

/// True if a TCP connection to the server's host:port succeeds within
/// `PROBE_TIMEOUT`.
pub fn is_reachable(base_url: &str) -> bool {
    crate::local_endpoint::is_reachable(base_url, 8001, PROBE_TIMEOUT)
}

pub fn launcher_path(project_root: &str, environment: &dyn Fn(&str) -> Option<String>) -> PathBuf {
    if let Some(raw) = environment(LAUNCHER_ENV)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
    {
        let path = PathBuf::from(raw);
        return if path.is_absolute() {
            path
        } else {
            Path::new(project_root).join(path)
        };
    }
    Path::new(project_root).join(LAUNCHER)
}

pub fn status(project_root: &str) -> LlamaServerStatus {
    let environment = |key: &str| std::env::var(key).ok();
    status_with(project_root, &environment)
}

pub fn status_with(
    project_root: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> LlamaServerStatus {
    let base_url = base_url(environment);
    let launcher_path = launcher_path(project_root, environment);
    LlamaServerStatus {
        reachable: is_reachable(&base_url),
        base_url,
        launcher_exists: launcher_path.is_file(),
        launcher_path,
        auto_start_enabled: should_auto_start(environment),
    }
}

pub fn render_status(status: &LlamaServerStatus) -> String {
    let mut lines = vec![
        crate::localization::translate(if status.reachable {
            "llama-server: reachable"
        } else {
            "llama-server: not reachable"
        })
        .to_string(),
        localized_format!("URL: {}", status.base_url),
        if status.launcher_exists {
            localized_format!("Launcher: {path}", path = status.launcher_path.display())
        } else {
            localized_format!(
                "Launcher: {path} (missing)",
                path = status.launcher_path.display()
            )
        },
        if status.auto_start_enabled {
            localized_format!(
                "Headless auto-start: enabled ({AUTO_START_ENV})",
                AUTO_START_ENV = AUTO_START_ENV
            )
        } else {
            localized_format!(
                "Headless auto-start: disabled ({AUTO_START_ENV})",
                AUTO_START_ENV = AUTO_START_ENV
            )
        },
    ];
    if status.launcher_exists {
        lines.push(
            crate::localization::translate("Actions: /llama-server start|stop|restart|status")
                .to_string(),
        );
    } else {
        lines.push(
            crate::localization::translate(
                "Install or point BURIN_LLAMA_SERVER_LAUNCHER at a launcher before start/stop.",
            )
            .to_string(),
        );
    }
    lines.join("\n")
}

/// Whether `path` is in `folder` as written, or once links are resolved.
fn is_inside(path: &Path, folder: &Path) -> bool {
    path.starts_with(folder)
        || matches!((path.canonicalize(), folder.canonicalize()), (Ok(path), Ok(folder)) if path.starts_with(&folder))
}

pub fn run_launcher(
    project_root: &str,
    action: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<LauncherRun, String> {
    if !matches!(action, "start" | "stop" | "restart") {
        return Err("Usage: /llama-server [status|start|stop|restart]".to_string());
    }
    let script = launcher_path(project_root, environment);
    if !script.is_file() {
        return Err(format!(
            "llama-server launcher not found: {}",
            script.display()
        ));
    }
    if is_inside(&script, project_root.as_ref()) {
        crate::project_git::require_trust(project_root.as_ref())?;
    }
    let output = crate::repo_command::repo_command(&script)
        .arg(action)
        .current_dir(project_root)
        .output()
        .map_err(|error| format!("failed to run {} {action}: {error}", script.display()))?;
    let run = LauncherRun {
        action: action.to_string(),
        status_code: output.status.code().unwrap_or(-1),
        stdout: strip_ansi(&String::from_utf8_lossy(&output.stdout))
            .trim_end()
            .to_string(),
        stderr: strip_ansi(&String::from_utf8_lossy(&output.stderr))
            .trim_end()
            .to_string(),
    };
    if output.status.success() {
        Ok(run)
    } else {
        Err(format_launcher_failure(&script, &run))
    }
}

pub fn render_launcher_run(run: &LauncherRun) -> String {
    let mut lines = vec![localized_format!("llama-server {} completed.", run.action)];
    if !run.stdout.trim().is_empty() {
        lines.push(run.stdout.clone());
    }
    if !run.stderr.trim().is_empty() {
        lines.push(run.stderr.clone());
    }
    lines.join("\n")
}

/// Actionable error shown after a connection probe to llama-server failed and
/// we did not (or could not) start it. It does not claim the server is down:
/// the endpoint may be blocked or otherwise unreachable from this process.
pub fn unreachable_message(base_url: &str, model_id: &str) -> String {
    format!(
        "A connection probe to llama-server at {base_url} failed, but the resolved model \
         '{model_id}' runs on the llamacpp provider.\n\
         Start it with `{LAUNCHER} start` (first run mmaps the GGUF and takes a \
         while), or pass `--model devstral-small-2` to use the zero-setup Ollama \
         route. Set {AUTO_START_ENV}=1 to auto-start it in headless runs.\n\
         (A model is never swapped automatically in headless runs so eval \
         results always reflect the model you asked for.)"
    )
}

/// Ensure the selected local HTTP model runtime is ready.
///
/// The catalog marks local OpenAI-compatible runtimes (`local`, `vllm`, `mlx`,
/// `llamacpp`, `ollama`, and future peers) with provider endpoint metadata.
/// Headless runs fail before entering the agent loop when that endpoint is
/// unreachable, so local-runtime mistakes surface as setup errors instead of
/// opaque provider failures mid-turn.
pub fn preflight(project_root: &str, provider: &str, model_id: &str) -> Result<(), String> {
    let check = preflight_readiness(project_root, provider, model_id)?;
    if let LocalEndpointCheck::Skipped { reason } = check {
        // This caller has no structured output to attach the notice to, so it
        // goes to stderr next to the turn's own diagnostics.
        eprintln!("{}", render_skipped_check_message(&reason));
    }
    Ok(())
}

/// The operator-facing notice for a check that did not run. Says SKIPPED before
/// it says anything else, so it can never be skimmed as a pass.
pub fn render_skipped_check_message(reason: &str) -> String {
    localized_format!("local endpoint check SKIPPED (not passed): {reason}\n  A sandbox refused the probe socket, so reachability could not be determined here. The model call itself is unaffected; an endpoint that is genuinely down still aborts the run as dead_provider.", reason = reason)
}

/// Resolve and verify the selected local HTTP model runtime.
///
/// `Verified` is the only variant that asserts the endpoint is good; see
/// [`LocalEndpointCheck`] for why the other two are kept apart.
pub fn preflight_readiness(
    project_root: &str,
    provider: &str,
    model_id: &str,
) -> Result<LocalEndpointCheck, String> {
    let environment = |key: &str| std::env::var(key).ok();
    preflight_readiness_with(project_root, provider, model_id, &environment)
}

/// Render a human-facing success message from an already-verified endpoint.
pub fn render_preflight_success_message(
    readiness: &LocalProviderReadiness,
    model_id: &str,
) -> String {
    let fallback_note = readiness
        .fallback_env
        .as_deref()
        .map(|env| localized_format!(" via {env}", env = env))
        .unwrap_or_default();
    localized_format!("{} provider endpoint is reachable at {}{fallback_note}; resolved model '{model_id}' runs on provider '{}'.",
        readiness.display_name, readiness.base_url, readiness.provider, fallback_note = fallback_note, model_id = model_id)
}

/// Testable core: `environment` resolves env vars so tests can drive branch
/// selection without mutating the process environment.
pub fn preflight_with(
    project_root: &str,
    provider: &str,
    model_id: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<(), String> {
    preflight_readiness_with(project_root, provider, model_id, environment).map(|_| ())
}

/// Testable core for [`preflight_readiness`].
pub fn preflight_readiness_with(
    project_root: &str,
    provider: &str,
    model_id: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<LocalEndpointCheck, String> {
    let catalog = ProviderCatalog::load_for_project(project_root);
    preflight_readiness_with_catalog(
        project_root,
        provider,
        model_id,
        environment,
        catalog.as_ref(),
    )
}

fn preflight_readiness_with_catalog(
    project_root: &str,
    provider: &str,
    model_id: &str,
    environment: &dyn Fn(&str) -> Option<String>,
    catalog: Option<&ProviderCatalog>,
) -> Result<LocalEndpointCheck, String> {
    let Some(profile) = local_provider_profile(provider, catalog) else {
        return Ok(LocalEndpointCheck::NotApplicable);
    };
    let primary_url = provider_base_url(&profile, environment);
    let initial_error = match provider_ready_endpoint(&profile, model_id, environment) {
        Ok(readiness) => return Ok(LocalEndpointCheck::Verified(readiness)),
        Err(error) => error,
    };
    // The probe could not run: a process sandbox refused the raw socket, which
    // it does regardless of whether the server is up. This check exists only to
    // fail EARLIER and more clearly than a mid-turn connect error would, so a
    // check that cannot run must not invent a failure — the run proceeds and
    // the real model call decides. A genuinely dead endpoint still aborts, as
    // `dead_provider` ("every case made zero LLM requests"), so degrading here
    // cannot turn an outage into a fabricated 0% pass rate.
    if initial_error.starts_with(PROBE_DENIED_PREFIX) {
        return Ok(LocalEndpointCheck::Skipped {
            reason: initial_error,
        });
    }
    if profile.provider == LLAMACPP_PROVIDER && should_auto_start(environment) {
        launch_server(project_root, environment)?;
        if wait_until_ready_for_model(&profile, &primary_url, model_id) {
            return Ok(LocalEndpointCheck::Verified(local_provider_readiness(
                &profile,
                primary_url,
                None,
            )));
        }
        return Err(format!(
            "llama-server did not become ready within {}s of auto-start at {primary_url}.",
            READY_TIMEOUT.as_secs()
        ));
    }
    Err(initial_error)
}

fn local_provider_profile(
    provider: &str,
    catalog: Option<&ProviderCatalog>,
) -> Option<LocalProviderProfile> {
    catalog
        .and_then(|catalog| catalog_local_provider_profile(provider, catalog))
        .or_else(|| built_in_local_provider_profile(provider))
}

fn catalog_local_provider_profile(
    provider: &str,
    catalog: &ProviderCatalog,
) -> Option<LocalProviderProfile> {
    let entry = catalog
        .providers
        .iter()
        .find(|entry| entry.id == provider)?;
    if !matches!(
        entry.classification,
        crate::model_catalog::ProviderClassification::Local
    ) {
        return None;
    }
    let endpoint = &entry.endpoint;
    let default_base_url = non_empty(&endpoint.base_url)?;
    let base_url_env = non_empty(endpoint.base_url_env.as_deref()?)?;
    let default_port = entry
        .local_runtime
        .as_ref()
        .and_then(|runtime| runtime.default_port)
        .unwrap_or_else(|| default_port_for_base_url(&default_base_url));
    Some(LocalProviderProfile {
        provider: entry.id.clone(),
        display_name: non_empty(&entry.display_name).unwrap_or_else(|| entry.id.clone()),
        default_base_url,
        base_url_env,
        remote_base_url_env: remote_base_url_env_for_provider(&entry.id).map(ToString::to_string),
        default_port,
    })
}

fn built_in_local_provider_profile(provider: &str) -> Option<LocalProviderProfile> {
    let (display_name, default_base_url, base_url_env, default_port) = match provider {
        LLAMACPP_PROVIDER => ("llama.cpp", DEFAULT_BASE_URL, BASE_URL_ENV, 8001),
        LOCAL_PROVIDER => (
            "Local OpenAI-compatible",
            LOCAL_DEFAULT_BASE_URL,
            LOCAL_BASE_URL_ENV,
            8000,
        ),
        VLLM_PROVIDER => ("vLLM", LOCAL_DEFAULT_BASE_URL, VLLM_BASE_URL_ENV, 8000),
        MLX_PROVIDER => ("MLX", MLX_DEFAULT_BASE_URL, MLX_BASE_URL_ENV, 8002),
        OLLAMA_PROVIDER => (
            "Ollama",
            OLLAMA_DEFAULT_BASE_URL,
            OLLAMA_BASE_URL_ENV,
            11434,
        ),
        _ => return None,
    };
    Some(LocalProviderProfile {
        provider: provider.to_string(),
        display_name: display_name.to_string(),
        default_base_url: default_base_url.to_string(),
        base_url_env: base_url_env.to_string(),
        remote_base_url_env: remote_base_url_env_for_provider(provider).map(ToString::to_string),
        default_port,
    })
}

fn remote_base_url_env_for_provider(provider: &str) -> Option<&'static str> {
    match provider {
        LLAMACPP_PROVIDER => Some(REMOTE_BASE_URL_ENV),
        _ => None,
    }
}

fn provider_base_url(
    profile: &LocalProviderProfile,
    environment: &dyn Fn(&str) -> Option<String>,
) -> String {
    environment(&profile.base_url_env)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| profile.default_base_url.clone())
}

fn provider_remote_base_url(
    profile: &LocalProviderProfile,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Option<(String, String)> {
    let env = profile.remote_base_url_env.as_deref()?;
    let value = environment(env)?.trim().trim_end_matches('/').to_string();
    if value.is_empty() {
        None
    } else {
        Some((env.to_string(), value))
    }
}

fn provider_ready_endpoint(
    profile: &LocalProviderProfile,
    model_id: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<LocalProviderReadiness, String> {
    let primary_url = provider_base_url(profile, environment);
    let remote = provider_remote_base_url(profile, environment);
    let unconfigured_remote_env = if remote.is_none() {
        profile.remote_base_url_env.as_deref()
    } else {
        None
    };
    match provider_ready_for_model(profile, &primary_url, model_id, unconfigured_remote_env) {
        Ok(()) => Ok(local_provider_readiness(profile, primary_url, None)),
        Err(primary_error) => {
            if let Some((remote_env, remote_url)) = remote {
                if remote_url != primary_url {
                    return match provider_ready_for_model(profile, &remote_url, model_id, None) {
                        Ok(()) => Ok(local_provider_readiness(profile, remote_url, Some(remote_env))),
                        Err(remote_error) => Err(format!(
                            "{primary_error}\nRemote fallback {remote_env}={remote_url} was configured but also failed: {remote_error}"
                        )),
                    };
                }
            }
            Err(primary_error)
        }
    }
}

fn local_provider_readiness(
    profile: &LocalProviderProfile,
    base_url: String,
    fallback_env: Option<String>,
) -> LocalProviderReadiness {
    LocalProviderReadiness {
        provider: profile.provider.clone(),
        display_name: profile.display_name.clone(),
        base_url,
        fallback_env,
    }
}

fn provider_ready_for_model(
    profile: &LocalProviderProfile,
    base_url: &str,
    model_id: &str,
    unconfigured_remote_env: Option<&str>,
) -> Result<(), String> {
    let served = openai_compatible_model_ids(profile, base_url, model_id, unconfigured_remote_env)?;
    if served.is_empty() {
        return Err(format!(
            "{} provider endpoint returned no model ids from /v1/models for resolved model '{model_id}'.",
            profile.display_name
        ));
    }
    if served.iter().any(|id| id == model_id) {
        return Ok(());
    }
    Err(format!(
        "{} provider endpoint is reachable at {base_url}, but /v1/models does not list \
         the resolved model '{model_id}'. Served models: {}.\n\
         Start the local server with the requested model, pass a matching --model, or set {} \
         to the endpoint that serves '{model_id}'.\n\
         (A model is never swapped automatically in headless runs so eval results always \
         reflect the model you asked for.)",
        profile.display_name,
        render_model_ids(&served),
        profile.base_url_env
    ))
}

fn wait_until_ready_for_model(
    profile: &LocalProviderProfile,
    base_url: &str,
    model_id: &str,
) -> bool {
    let deadline = Instant::now() + READY_TIMEOUT;
    loop {
        if provider_ready_for_model(profile, base_url, model_id, None).is_ok() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        sleep(Duration::from_millis(1500));
    }
}

fn openai_compatible_model_ids(
    profile: &LocalProviderProfile,
    base_url: &str,
    model_id: &str,
    unconfigured_remote_env: Option<&str>,
) -> Result<Vec<String>, String> {
    let request = models_probe_request(base_url, profile.default_port).ok_or_else(|| {
        format!(
            "{} provider endpoint has an invalid base URL '{base_url}' for resolved model \
             '{model_id}'. Set {} to an http://host:port endpoint.",
            profile.display_name, profile.base_url_env
        )
    })?;
    let body = read_local_http_json(&request).map_err(|error| match error {
        // A denied probe says nothing about the server, so it must not be
        // rewritten into "start the server" advice.
        LocalHttpProbeError::Denied(detail) => format!("{PROBE_DENIED_PREFIX}{detail}"),
        LocalHttpProbeError::NameResolution(detail) => provider_name_resolution_message(
            profile,
            base_url,
            model_id,
            &detail,
            unconfigured_remote_env,
        ),
        LocalHttpProbeError::Connection(detail) => provider_unreachable_message(
            profile,
            base_url,
            model_id,
            &detail,
            unconfigured_remote_env,
        ),
        LocalHttpProbeError::Exchange(detail) => format!(
            "{} provider endpoint is reachable at {base_url}, but /v1/models is not usable \
             for resolved model '{model_id}': {detail}.\n\
             Start a compatible local OpenAI server, pass a matching --model, or set {} to \
             the endpoint that serves '{model_id}'.",
            profile.display_name, profile.base_url_env
        ),
    })?;
    let parsed: Value = serde_json::from_str(&body).map_err(|error| {
        format!(
            "{} provider endpoint returned invalid JSON from /v1/models for resolved model \
             '{model_id}': {error}",
            profile.display_name
        )
    })?;
    let Some(items) = parsed.get("data").and_then(Value::as_array) else {
        return Err(format!(
            "{} provider endpoint returned /v1/models without a data array for resolved model \
             '{model_id}'.",
            profile.display_name
        ));
    };
    let ids: Vec<String> = items
        .iter()
        .filter_map(|item| item.get("id").and_then(Value::as_str))
        .map(ToString::to_string)
        .collect();
    Ok(ids)
}

/// Read installed model facts through the same bounded reader as preflight.
/// An empty measured inventory succeeds; an unreadable inventory stays an error.
pub fn installed_models(
    project_root: &str,
    catalog: &ProviderCatalog,
    provider: &str,
) -> Result<Vec<String>, String> {
    let profile = catalog_local_provider_profile(provider, catalog)
        .ok_or_else(|| format!("provider '{provider}' has no catalog local endpoint"))?;
    let environment = |key: &str| {
        std::env::var(key).ok().or_else(|| {
            crate::provider_env::dotenv_value_for_names(project_root, &[key.to_owned()])
                .map(|(_, value)| value)
        })
    };
    let url = provider_base_url(&profile, &environment);
    openai_compatible_model_ids(&profile, &url, "", None)
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ModelsProbeRequest {
    host: String,
    port: u16,
    host_header: String,
    path: String,
}

fn models_probe_request(base_url: &str, default_port: u16) -> Option<ModelsProbeRequest> {
    let trimmed = base_url.trim().trim_end_matches('/');
    let rest = trimmed.strip_prefix("http://")?;
    let (authority, path_prefix) = rest
        .split_once('/')
        .map(|(authority, path)| (authority, format!("/{path}")))
        .unwrap_or((rest, String::new()));
    let (host, port) = crate::local_endpoint::host_port(trimmed, default_port)?;
    let path = if path_prefix.is_empty() {
        "/v1/models".to_string()
    } else if path_prefix.trim_end_matches('/').ends_with("/v1") {
        format!("{}/models", path_prefix.trim_end_matches('/'))
    } else {
        format!("{}/v1/models", path_prefix.trim_end_matches('/'))
    };
    Some(ModelsProbeRequest {
        host,
        port,
        host_header: authority.to_string(),
        path,
    })
}

fn read_local_http_json(request: &ModelsProbeRequest) -> Result<String, LocalHttpProbeError> {
    let addrs: Vec<_> = (request.host.as_str(), request.port)
        .to_socket_addrs()
        .map_err(|error| {
            LocalHttpProbeError::NameResolution(format!(
                "resolve {}:{} failed: {error}",
                request.host, request.port
            ))
        })?
        .collect();
    let deadline = Instant::now() + PROBE_TIMEOUT;
    let mut stream = 'connect: loop {
        let mut last_error = None;
        for addr in &addrs {
            match TcpStream::connect_timeout(addr, Duration::from_millis(100)) {
                Ok(open) => break 'connect open,
                Err(error) => last_error = Some(error),
            }
        }
        if Instant::now() >= deadline {
            // A DENIED connect is not a down server. Under a process sandbox
            // that forbids raw sockets the syscall returns EPERM/EACCES no
            // matter what is listening, so retrying and reporting "not
            // running" would both be wrong. Say what happened and let the
            // caller decide; `PROBE_DENIED_PREFIX` is how it tells the two
            // apart.
            if last_error
                .as_ref()
                .is_some_and(|error| error.kind() == ErrorKind::PermissionDenied)
            {
                return Err(LocalHttpProbeError::Denied(format!(
                    "{}:{} refused the probe socket: {}",
                    request.host,
                    request.port,
                    last_error.expect("checked above")
                )));
            }
            return Err(LocalHttpProbeError::Connection(format!(
                "connect {}:{} failed: {}",
                request.host,
                request.port,
                last_error
                    .map(|error| error.to_string())
                    .unwrap_or_else(|| "no resolved address".to_string())
            )));
        }
        sleep(Duration::from_millis(20));
    };
    stream
        .set_read_timeout(Some(PROBE_TIMEOUT))
        .map_err(|error| {
            LocalHttpProbeError::Exchange(format!("set read timeout failed: {error}"))
        })?;
    stream
        .set_write_timeout(Some(PROBE_TIMEOUT))
        .map_err(|error| {
            LocalHttpProbeError::Exchange(format!("set write timeout failed: {error}"))
        })?;
    let http_request = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
        request.path, request.host_header
    );
    stream.write_all(http_request.as_bytes()).map_err(|error| {
        LocalHttpProbeError::Exchange(format!("write /v1/models request failed: {error}"))
    })?;
    let mut response = Vec::new();
    stream
        .take(MODELS_RESPONSE_LIMIT + 1)
        .read_to_end(&mut response)
        .map_err(|error| {
            LocalHttpProbeError::Exchange(format!("read /v1/models response failed: {error}"))
        })?;
    if response.len() as u64 > MODELS_RESPONSE_LIMIT {
        return Err(LocalHttpProbeError::Exchange(
            "local model inventory exceeded response limit".to_string(),
        ));
    }
    parse_http_response(&response).map_err(LocalHttpProbeError::Exchange)
}

fn parse_http_response(response: &[u8]) -> Result<String, String> {
    let text = String::from_utf8_lossy(response);
    let (header, body) = text
        .split_once("\r\n\r\n")
        .or_else(|| text.split_once("\n\n"))
        .ok_or_else(|| "missing HTTP response header terminator".to_string())?;
    let status_line = header
        .lines()
        .next()
        .ok_or_else(|| "missing HTTP status line".to_string())?;
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|raw| raw.parse::<u16>().ok())
        .ok_or_else(|| format!("invalid HTTP status line '{status_line}'"))?;
    if !(200..300).contains(&status_code) {
        return Err(format!("/v1/models returned HTTP {status_code}"));
    }
    Ok(body.to_string())
}

fn render_model_ids(ids: &[String]) -> String {
    if ids.is_empty() {
        return crate::localization::translate("<none>").to_string();
    }
    let mut rendered = ids.iter().take(8).cloned().collect::<Vec<_>>().join(", ");
    if ids.len() > 8 {
        rendered.push_str(&localized_format!(", ... ({} total)", ids.len()));
    }
    rendered
}

fn provider_unreachable_message(
    profile: &LocalProviderProfile,
    base_url: &str,
    model_id: &str,
    detail: &str,
    unconfigured_remote_env: Option<&str>,
) -> String {
    if profile.provider == LLAMACPP_PROVIDER {
        let mut message = format!(
            "{}\nConnection error: {detail}.",
            unreachable_message(base_url, model_id)
        );
        append_remote_endpoint_hint(&mut message, unconfigured_remote_env);
        return message;
    }
    let mut message = format!(
        "A connection probe to {} provider endpoint at {base_url} failed, but the resolved model \
         '{model_id}' runs on provider '{}'.\n\
         Start the matching local OpenAI-compatible server, or set {} to a \
         reachable base URL for that provider.",
        profile.display_name, profile.provider, profile.base_url_env
    );
    if let Some(hint) = local_provider_start_hint(&profile.provider) {
        message.push('\n');
        message.push_str(hint);
    }
    message.push_str(
        "\n(A model is never swapped automatically in headless runs so eval \
         results always reflect the model you asked for.)",
    );
    message.push_str(&format!("\nConnection error: {detail}."));
    append_remote_endpoint_hint(&mut message, unconfigured_remote_env);
    message
}

fn provider_name_resolution_message(
    profile: &LocalProviderProfile,
    base_url: &str,
    model_id: &str,
    detail: &str,
    unconfigured_remote_env: Option<&str>,
) -> String {
    let mut message = format!(
        "Could not resolve the host in {base_url} from this process, so no connection probe was \
         attempted. The server may still be running.\n\
         Resolution error: {detail}.\n\
         The resolved model '{model_id}' runs on provider '{}'. Set {} to a hostname this \
         process can resolve or to the endpoint's literal IP address.",
        profile.provider, profile.base_url_env
    );
    append_remote_endpoint_hint(&mut message, unconfigured_remote_env);
    message
}

fn append_remote_endpoint_hint(message: &mut String, remote_env: Option<&str>) {
    if let Some(remote_env) = remote_env {
        message.push_str(&format!(
            "\nIf the server is on another LAN host, set {remote_env} to that endpoint."
        ));
    }
}

fn local_provider_start_hint(provider: &str) -> Option<&'static str> {
    match provider {
        LOCAL_PROVIDER | VLLM_PROVIDER => Some(
            "For Burin's Gemma 4 vLLM route, use `scripts/local-vllm-gemma4.sh start` \
             and `scripts/local-vllm-gemma4.sh wait`.",
        ),
        MLX_PROVIDER => Some(
            "For Burin's MLX route, use `scripts/install-mlx-server.sh` once, then \
             `scripts/local-mlx-qwen36-27b.sh start`.",
        ),
        OLLAMA_PROVIDER => Some("For Ollama routes, start the Ollama app or run `ollama serve`."),
        _ => None,
    }
}

fn default_port_for_base_url(base_url: &str) -> u16 {
    let default = if base_url.starts_with("https://") {
        443
    } else {
        80
    };
    crate::local_endpoint::host_port(base_url, default)
        .map(|(_, port)| port)
        .unwrap_or(default)
}

fn non_empty(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn launch_server(
    project_root: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<(), String> {
    run_launcher(project_root, "start", environment).map(|_| ())
}

fn format_launcher_failure(script: &Path, run: &LauncherRun) -> String {
    let mut message = localized_format!(
        "{} {} exited with status {}",
        script.display(),
        run.action,
        run.status_code
    );
    if !run.stderr.trim().is_empty() {
        message.push_str(": ");
        message.push_str(run.stderr.trim());
    } else if !run.stdout.trim().is_empty() {
        message.push_str(": ");
        message.push_str(run.stdout.trim());
    }
    message
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::mpsc;
    use std::thread;
    use std::time::Duration as StdDuration;

    fn env_from(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let owned: Vec<(String, String)> = pairs
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect();
        move |key: &str| {
            owned
                .iter()
                .find(|(name, _)| name == key)
                .map(|(_, value)| value.clone())
        }
    }

    fn catalog_with_provider(
        provider: &str,
        classification: &str,
        base_url: &str,
        base_url_env: &str,
        default_port: Option<u16>,
    ) -> ProviderCatalog {
        let local_runtime = default_port
            .map(|port| format!(r#", "local_runtime": {{"default_port": {port}}}"#))
            .unwrap_or_default();
        crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(&format!(
            r#"{{
              "providers": [{{
                "id": "{provider}",
                "display_name": "Fixture provider",
                "classification": "{classification}",
                "endpoint": {{
                  "base_url": "{base_url}",
                  "base_url_env": "{base_url_env}"
                }}
                {local_runtime}
              }}]
            }}"#
        ))
        .expect("fixture catalog")
    }

    fn openai_models_server(model_ids: &[&str]) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake local runtime");
        let base_url = format!("http://{}", listener.local_addr().expect("local addr"));
        let data = model_ids
            .iter()
            .map(|id| serde_json::json!({ "id": id, "object": "model" }))
            .collect::<Vec<_>>();
        let body = serde_json::json!({ "object": "list", "data": data }).to_string();
        let (ready_tx, ready_rx) = mpsc::channel();
        thread::spawn(move || {
            let _ = ready_tx.send(());
            let Ok((mut stream, _)) = listener.accept() else {
                return;
            };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes());
        });
        ready_rx
            .recv_timeout(StdDuration::from_secs(1))
            .expect("fake local runtime thread ready");
        base_url
    }

    #[test]
    fn host_port_parses_scheme_port_and_path() {
        assert_eq!(
            host_port("http://127.0.0.1:8001"),
            Some(("127.0.0.1".to_string(), 8001))
        );
        assert_eq!(
            host_port("http://localhost:8123/v1/models"),
            Some(("localhost".to_string(), 8123))
        );
        assert_eq!(
            host_port("http://example.test"),
            Some(("example.test".to_string(), 8001))
        );
        assert_eq!(host_port(""), None);
    }

    #[test]
    fn base_url_prefers_env_then_default() {
        assert_eq!(base_url(&env_from(&[])), DEFAULT_BASE_URL);
        assert_eq!(
            base_url(&env_from(&[(BASE_URL_ENV, "  ")])),
            DEFAULT_BASE_URL
        );
        assert_eq!(
            base_url(&env_from(&[(BASE_URL_ENV, "http://10.0.0.2:9000")])),
            "http://10.0.0.2:9000"
        );
    }

    #[test]
    fn auto_start_is_opt_in() {
        assert!(!should_auto_start(&env_from(&[])));
        for off in ["0", "false", "no", "off", "", "garbage"] {
            assert!(
                !should_auto_start(&env_from(&[(AUTO_START_ENV, off)])),
                "'{off}' must not enable headless auto-start"
            );
        }
        for on in ["1", "true", "yes", "on", "ON", "Yes"] {
            assert!(should_auto_start(&env_from(&[(AUTO_START_ENV, on)])));
        }
    }

    #[test]
    fn models_probe_request_handles_root_and_versioned_base_urls() {
        assert_eq!(
            models_probe_request("http://127.0.0.1:8000", 8000).map(|request| request.path),
            Some("/v1/models".to_string())
        );
        assert_eq!(
            models_probe_request("http://127.0.0.1:8000/v1", 8000).map(|request| request.path),
            Some("/v1/models".to_string())
        );
        assert_eq!(
            models_probe_request("http://127.0.0.1:8000/openai", 8000).map(|request| request.path),
            Some("/openai/v1/models".to_string())
        );
    }

    #[test]
    fn launcher_path_prefers_override_and_resolves_relative_to_project() {
        assert_eq!(
            launcher_path("/repo", &env_from(&[])),
            PathBuf::from("/repo").join(LAUNCHER)
        );
        assert_eq!(
            launcher_path(
                "/repo",
                &env_from(&[(LAUNCHER_ENV, "fixtures/fake-llama.sh")])
            ),
            PathBuf::from("/repo/fixtures/fake-llama.sh")
        );
        assert_eq!(
            launcher_path("/repo", &env_from(&[(LAUNCHER_ENV, "/tmp/fake.sh")])),
            PathBuf::from("/tmp/fake.sh")
        );
    }

    /// The launcher counts as the folder's own however it is named, so it waits
    /// for trust through a link too.
    #[cfg(unix)]
    #[test]
    fn a_launcher_reached_through_a_link_waits_for_the_folders_trust() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        use std::os::unix::fs::{symlink, PermissionsExt};
        let base = tempfile::tempdir().unwrap();
        let base = base.path().canonicalize().unwrap();
        let (folder, link, mark) = (base.join("folder"), base.join("link"), base.join("ran"));
        std::fs::create_dir(&folder).unwrap();
        symlink(&folder, &link).unwrap();
        let script = folder.join("launcher");
        std::fs::write(&script, format!("#!/bin/sh\n: > '{}'\n", mark.display())).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        let named = link.join("launcher");
        let environment = env_from(&[(LAUNCHER_ENV, named.to_str().unwrap())]);
        let project = folder.to_str().unwrap();

        run_launcher(project, "start", &environment).unwrap_err();
        assert!(!mark.exists());
        crate::workspace_trust::declare_trusted_for_run(project);
        run_launcher(project, "start", &environment).unwrap();
        assert!(mark.exists());
    }

    /// A refused connection is still a hard failure: nothing is listening, and
    /// the operator needs the "start the server" advice.
    #[test]
    fn refused_endpoint_still_fails_preflight() {
        let result = preflight_readiness_with(
            "/definitely-missing-repo",
            LLAMACPP_PROVIDER,
            "qwen3.6-35b-a3b-ud-q4-k-xl",
            // Port 1 has nothing on it, so the connect is REFUSED rather than
            // denied — the case this degradation must not swallow.
            &env_from(&[(BASE_URL_ENV, "http://127.0.0.1:1")]),
        );
        let message = result.expect_err("a refused endpoint fails");
        assert!(
            message.contains("connection probe to llama-server") && message.contains("failed"),
            "a refused endpoint keeps its actionable message: {message}"
        );
        assert!(
            !message.contains("is not reachable"),
            "failure does not overclaim: {message}"
        );
        assert!(
            !message.starts_with(PROBE_DENIED_PREFIX),
            "refused is not denied: {message}"
        );
    }

    /// A DENIED probe is inconclusive, not a failure. Under a process sandbox
    /// that forbids raw sockets the connect returns EPERM whatever is
    /// listening, so treating it as "server down" made local-model evals
    /// impossible on Linux while the model call itself worked fine.
    #[test]
    fn denied_probe_is_inconclusive_not_a_failure() {
        let denied = format!("{PROBE_DENIED_PREFIX}127.0.0.1:8001 refused the probe socket: eperm");
        assert!(
            denied.starts_with(PROBE_DENIED_PREFIX),
            "the denial marker is what preflight branches on"
        );
        let refused = "connect 127.0.0.1:8001 failed: Connection refused".to_string();
        assert!(
            !refused.starts_with(PROBE_DENIED_PREFIX),
            "a refused connect must not be mistaken for a denied one"
        );
    }

    /// A skip must never be mistaken for a pass — not by a caller reaching for
    /// the endpoint, and not by an operator reading the notice.
    #[test]
    fn a_skipped_check_yields_no_endpoint_and_says_so() {
        let skipped = LocalEndpointCheck::Skipped {
            reason: format!("{PROBE_DENIED_PREFIX}127.0.0.1:8001 refused the probe socket: eperm"),
        };
        let LocalEndpointCheck::Skipped { reason } = skipped.clone() else {
            panic!("constructed a Skipped");
        };
        assert!(
            skipped.into_verified().is_none(),
            "a skipped check hands back no verified endpoint"
        );
        let notice = render_skipped_check_message(&reason);
        assert!(
            notice.contains("SKIPPED (not passed)"),
            "the notice leads with the fact that nothing was verified: {notice}"
        );
        assert!(
            notice.contains("dead_provider"),
            "and names the backstop that still catches a genuinely down endpoint: {notice}"
        );
    }

    /// The hosted case is distinct from the skipped one: nothing to check is
    /// not the same claim as could not check.
    #[test]
    fn hosted_provider_is_not_applicable_rather_than_skipped() {
        let check = preflight_readiness_with_catalog(
            "/repo",
            "anthropic",
            "claude-haiku-4-5",
            &env_from(&[]),
            None,
        )
        .expect("a hosted provider has nothing to fail on");
        assert_eq!(check, LocalEndpointCheck::NotApplicable);
    }

    #[test]
    fn status_renders_missing_launcher_guidance() {
        let status = status_with(
            "/definitely-missing-repo",
            &env_from(&[(BASE_URL_ENV, "http://127.0.0.1:1")]),
        );
        let notice = render_status(&status);
        assert!(notice.contains("llama-server: not reachable"));
        assert!(notice.contains("http://127.0.0.1:1"));
        assert!(notice.contains("missing"));
        assert!(notice.contains(LAUNCHER_ENV));
    }

    #[test]
    fn strip_ansi_removes_launcher_color_sequences() {
        assert_eq!(
            crate::text::strip_ansi("\u{1b}[1;36m>>> start\u{1b}[0m\n"),
            ">>> start\n"
        );
    }

    #[test]
    fn hosted_provider_is_a_noop() {
        assert!(preflight_with(
            "/nonexistent",
            "openrouter",
            "google/gemini-2.5-flash",
            &env_from(&[])
        )
        .is_ok());
    }

    #[test]
    fn unreachable_message_is_actionable() {
        let message = unreachable_message(DEFAULT_BASE_URL, "qwen3.6-35b-a3b-ud-q4-k-xl");
        assert!(message.contains(DEFAULT_BASE_URL));
        assert!(message.contains("local-llama-qwen36.sh start"));
        assert!(message.contains("--model devstral-small-2"));
        assert!(message.contains(AUTO_START_ENV));
        assert!(message.contains("connection probe"));
        assert!(!message.contains("is not reachable"));
    }

    #[test]
    fn unresolved_hostname_names_dns_and_void_connection_probe() {
        let env = env_from(&[(
            BASE_URL_ENV,
            "http://definitely-not-a-real-burin-host.invalid:8001",
        )]);
        let message = preflight_with("/nonexistent", LLAMACPP_PROVIDER, "qwen3.6", &env)
            .expect_err("an unresolvable hostname fails preflight");
        assert!(message.contains("Could not resolve the host"), "{message}");
        assert!(
            message.contains("no connection probe was attempted"),
            "{message}"
        );
        assert!(message.contains("server may still be running"), "{message}");
        assert!(message.contains("literal IP address"), "{message}");
        assert!(message.contains(REMOTE_BASE_URL_ENV), "{message}");
        assert!(message.contains("another LAN host"), "{message}");
        assert!(!message.contains("is not reachable"), "{message}");
        assert!(
            !message.contains("local-llama-qwen36.sh start"),
            "{message}"
        );
    }

    #[test]
    fn llamacpp_down_without_opt_in_errors_with_guidance() {
        let env = env_from(&[(BASE_URL_ENV, "http://127.0.0.1:1")]);
        let err = preflight_with("/nonexistent", LLAMACPP_PROVIDER, "qwen3.6", &env)
            .expect_err("unreachable llamacpp must error");
        assert!(err.contains("connection probe"));
        assert!(err.contains("--model devstral-small-2"));
        assert!(err.contains(REMOTE_BASE_URL_ENV), "{err}");
        assert!(err.contains("another LAN host"), "{err}");
    }

    #[test]
    fn llamacpp_remote_fallback_satisfies_preflight_when_primary_is_down() {
        let remote = openai_models_server(&["qwen3.6"]);
        let env = env_from(&[
            (BASE_URL_ENV, "http://127.0.0.1:1"),
            (REMOTE_BASE_URL_ENV, remote.as_str()),
        ]);
        preflight_with("/nonexistent", LLAMACPP_PROVIDER, "qwen3.6", &env)
            .expect("reachable LAN llama.cpp endpoint should satisfy preflight");
    }

    #[test]
    fn llamacpp_remote_fallback_is_named_when_it_also_fails() {
        let env = env_from(&[
            (BASE_URL_ENV, "http://127.0.0.1:1"),
            (REMOTE_BASE_URL_ENV, "http://127.0.0.1:2"),
        ]);
        let err = preflight_with("/nonexistent", LLAMACPP_PROVIDER, "qwen3.6", &env)
            .expect_err("dead primary plus dead remote must fail");
        assert!(err.contains("http://127.0.0.1:1"), "{err}");
        assert!(err.contains(REMOTE_BASE_URL_ENV), "{err}");
        assert!(err.contains("http://127.0.0.1:2"), "{err}");
        assert!(err.contains("also failed"), "{err}");
        assert!(!err.contains("another LAN host"), "{err}");
    }

    #[test]
    fn llamacpp_success_message_names_remote_fallback() {
        let remote = openai_models_server(&["qwen3.6"]);
        let env = env_from(&[
            (BASE_URL_ENV, "http://127.0.0.1:1"),
            (REMOTE_BASE_URL_ENV, remote.as_str()),
        ]);
        let readiness = preflight_readiness_with_catalog(
            "/nonexistent",
            LLAMACPP_PROVIDER,
            "qwen3.6",
            &env,
            None,
        )
        .expect("remote endpoint should satisfy preflight")
        .into_verified()
        .expect("llama.cpp is a local runtime");
        let message = render_preflight_success_message(&readiness, "qwen3.6");
        assert!(message.contains(remote.as_str()), "{message}");
        assert!(message.contains(REMOTE_BASE_URL_ENV), "{message}");
    }

    #[test]
    fn catalog_local_provider_down_errors_with_endpoint_guidance() {
        let catalog = catalog_with_provider(
            LOCAL_PROVIDER,
            "local",
            LOCAL_DEFAULT_BASE_URL,
            LOCAL_BASE_URL_ENV,
            Some(8000),
        );
        let env = env_from(&[(LOCAL_BASE_URL_ENV, "http://127.0.0.1:1")]);
        let err = preflight_readiness_with_catalog(
            "/repo",
            LOCAL_PROVIDER,
            "gemma-4-26b-a4b-it-fp8",
            &env,
            Some(&catalog),
        )
        .expect_err("unreachable local provider must error");
        assert!(err.contains("connection probe to Fixture provider provider endpoint"));
        assert!(err.contains("gemma-4-26b-a4b-it-fp8"));
        assert!(err.contains(LOCAL_BASE_URL_ENV));
        assert!(err.contains("local-vllm-gemma4.sh start"));
    }

    #[test]
    fn catalog_hosted_provider_stays_noop_even_with_endpoint() {
        let catalog = catalog_with_provider(
            "fixture-hosted",
            "hosted",
            "https://api.example.test/v1",
            "FIXTURE_BASE_URL",
            None,
        );
        assert!(preflight_readiness_with_catalog(
            "/repo",
            "fixture-hosted",
            "model",
            &env_from(&[]),
            Some(&catalog)
        )
        .is_ok());
    }

    #[test]
    fn catalog_local_provider_uses_endpoint_env_name() {
        let catalog = catalog_with_provider(
            VLLM_PROVIDER,
            "local",
            "http://localhost:8000",
            "FIXTURE_VLLM_BASE_URL",
            Some(8000),
        );
        let env = env_from(&[("FIXTURE_VLLM_BASE_URL", "http://127.0.0.1:1")]);
        let err = preflight_readiness_with_catalog(
            "/repo",
            VLLM_PROVIDER,
            "served-model",
            &env,
            Some(&catalog),
        )
        .expect_err("unreachable vllm provider must error");
        assert!(err.contains("FIXTURE_VLLM_BASE_URL"));
        assert!(err.contains("http://127.0.0.1:1"));
    }

    #[test]
    fn catalog_local_provider_requires_served_model_identity() {
        let catalog = catalog_with_provider(
            LOCAL_PROVIDER,
            "local",
            LOCAL_DEFAULT_BASE_URL,
            LOCAL_BASE_URL_ENV,
            Some(8000),
        );
        let base_url = openai_models_server(&["gemma-4-e4b-it"]);
        let env = env_from(&[(LOCAL_BASE_URL_ENV, base_url.as_str())]);
        let err = preflight_readiness_with_catalog(
            "/repo",
            LOCAL_PROVIDER,
            "gemma-4-26b-a4b-it",
            &env,
            Some(&catalog),
        )
        .expect_err("served Gemma e4b must not satisfy a 26B preflight");
        assert!(err.contains("/v1/models does not list"), "{err}");
        assert!(err.contains("gemma-4-e4b-it"), "{err}");
        assert!(err.contains("gemma-4-26b-a4b-it"), "{err}");
    }

    #[test]
    fn catalog_local_provider_accepts_matching_served_model_identity() {
        let catalog = catalog_with_provider(
            LOCAL_PROVIDER,
            "local",
            LOCAL_DEFAULT_BASE_URL,
            LOCAL_BASE_URL_ENV,
            Some(8000),
        );
        let base_url = openai_models_server(&["gemma-4-26b-a4b-it"]);
        let env = env_from(&[(LOCAL_BASE_URL_ENV, base_url.as_str())]);
        preflight_readiness_with_catalog(
            "/repo",
            LOCAL_PROVIDER,
            "gemma-4-26b-a4b-it",
            &env,
            Some(&catalog),
        )
        .expect("matching local model identity should pass");
    }

    #[test]
    fn installed_inventory_distinguishes_served_empty_and_unreachable() {
        for models in [vec!["served:latest"], vec![]] {
            let url = openai_models_server(&models);
            let catalog = catalog_with_provider(
                LOCAL_PROVIDER,
                "local",
                &url,
                "BURIN_INVENTORY_FIXTURE_URL",
                Some(8000),
            );
            assert_eq!(
                installed_models("/nonexistent", &catalog, LOCAL_PROVIDER).unwrap(),
                models
            );
        }
        let catalog = catalog_with_provider(
            LOCAL_PROVIDER,
            "local",
            "http://127.0.0.1:1",
            "BURIN_INVENTORY_FIXTURE_URL",
            Some(8000),
        );
        assert!(installed_models("/nonexistent", &catalog, LOCAL_PROVIDER).is_err());
    }
}
