use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use burin_tui_permissions::permission_policy::TrustLevel;
use burin_tui_util::paths::prepare_harn_state_dir;
use burin_tui_util::private_state::write_private_atomic;
use burin_tui_util::timestamp::now_iso;
use serde_json::{json, Value};

use super::selfcontained::find_harn_binary;
use crate::cli::PassthroughArgs;
use crate::exit;
use crate::interrupt::{ChildStep, ChildSupervisor};

const DEFAULT_API_BIND: &str = "127.0.0.1:8787";
const DEFAULT_ACP_WS_BIND: &str = "127.0.0.1:8789";
const DEFAULT_PROTOCOL_VERSION: &str = burin_tui_protocol::AGENTS_PROTOCOL_VERSION;

// ============================================================================
// serve
// ============================================================================

/// Parsed `serve` options (port of `parseServeOptions`).
#[derive(Debug, Default)]
struct ServeOptions {
    bind: Option<String>,
    public_url: Option<String>,
    api_key: Option<String>,
    pipeline: Option<String>,
    transport: ServeTransport,
    session_environment: SessionEnvironment,
    json: bool,
    dry_run: bool,
    no_auth: bool,
    no_web: bool,
    runtime_child: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ServeTransport {
    #[default]
    AgentsApi,
    AcpWebSocket,
}

/// The environment policy the ACP server applies to a client whose
/// `session/new` states none. Burin states it at launch so a standard editor
/// can open a session; a client that states a policy still wins.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum SessionEnvironment {
    /// The user's launch environment minus provider credentials: an editor's
    /// agent builds and tests with the same toolchain, agents and config the
    /// user's own terminal has, as Burin's own clients already request.
    #[default]
    Inherited,
    Isolated,
}

impl SessionEnvironment {
    const fn wire_name(self) -> &'static str {
        match self {
            Self::Inherited => "inherited",
            Self::Isolated => "isolated",
        }
    }

    const fn policy(self) -> burin_tui_engine::SessionEnvironmentPolicy {
        match self {
            Self::Inherited => burin_tui_engine::SessionEnvironmentPolicy::Inherited,
            Self::Isolated => burin_tui_engine::SessionEnvironmentPolicy::Isolated,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ControlCapability {
    Prompt,
    Cancel,
    Steer,
    PermissionResponse,
    HitlResponse,
    WorkspaceFiles,
    WorkflowTriggerRuns,
    SessionList,
    SessionLoad,
    SessionResume,
}

impl ControlCapability {
    const fn wire_name(self) -> &'static str {
        match self {
            Self::Prompt => "prompt",
            Self::Cancel => "cancel",
            Self::Steer => "steer",
            Self::PermissionResponse => "permission_response",
            Self::HitlResponse => "hitl_response",
            Self::WorkspaceFiles => "workspace_files",
            Self::WorkflowTriggerRuns => "workflow_trigger_runs",
            Self::SessionList => "session_list",
            Self::SessionLoad => "session_load",
            Self::SessionResume => "session_resume",
        }
    }
}

const AGENTS_API_CONTROLS: &[ControlCapability] = &[
    ControlCapability::Prompt,
    ControlCapability::Cancel,
    ControlCapability::Steer,
    ControlCapability::PermissionResponse,
    ControlCapability::HitlResponse,
    ControlCapability::WorkspaceFiles,
    ControlCapability::WorkflowTriggerRuns,
    ControlCapability::SessionList,
    ControlCapability::SessionLoad,
    ControlCapability::SessionResume,
];

const ACP_WEBSOCKET_CONTROLS: &[ControlCapability] = &[
    ControlCapability::Prompt,
    ControlCapability::Cancel,
    ControlCapability::Steer,
    ControlCapability::PermissionResponse,
    ControlCapability::HitlResponse,
    ControlCapability::SessionList,
    ControlCapability::SessionLoad,
    ControlCapability::SessionResume,
];

impl ServeTransport {
    const fn wire_name(self) -> &'static str {
        match self {
            Self::AgentsApi => "agents-api",
            Self::AcpWebSocket => "acp-websocket",
        }
    }

    const fn control_capabilities(self) -> &'static [ControlCapability] {
        match self {
            Self::AgentsApi => AGENTS_API_CONTROLS,
            Self::AcpWebSocket => ACP_WEBSOCKET_CONTROLS,
        }
    }

    fn control_capability_wire_names(self) -> Vec<&'static str> {
        self.control_capabilities()
            .iter()
            .map(|capability| capability.wire_name())
            .collect()
    }
}

fn parse_serve_options(args: &[String]) -> Result<ServeOptions> {
    let mut options = ServeOptions::default();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "--json" => options.json = true,
            "--dry-run" => options.dry_run = true,
            "--no-auth" => options.no_auth = true,
            "--no-web" => options.no_web = true,
            "--runtime-child" => options.runtime_child = true,
            _ => {
                let (name, value, consumed) = parse_value_flag(arg, args.get(index + 1))?;
                match name {
                    Some("--bind") => options.bind = Some(value),
                    Some("--public-url") => options.public_url = Some(value),
                    Some("--api-key") => options.api_key = Some(value),
                    Some("--pipeline") => options.pipeline = Some(value),
                    Some("--transport") => options.transport = parse_serve_transport(&value)?,
                    Some("--session-environment") => {
                        options.session_environment = match value.as_str() {
                            "inherited" => SessionEnvironment::Inherited,
                            "isolated" => SessionEnvironment::Isolated,
                            other => {
                                return Err(usage_err(&format!(
                                    "Unknown session environment: {other}. Use inherited or isolated."
                                )))
                            }
                        }
                    }
                    // --web-bind / --web-url are accepted for arg parity but the
                    // browser console is deferred; they have no effect here.
                    Some("--web-bind") | Some("--web-url") => {}
                    _ => return Err(usage_err(&format!("Unknown serve option: {arg}"))),
                }
                if consumed {
                    index += 1;
                }
            }
        }
        index += 1;
    }
    Ok(options)
}

fn parse_serve_transport(value: &str) -> Result<ServeTransport> {
    match value {
        "agents-api" | "api" | "harn-agents-api-sse" => Ok(ServeTransport::AgentsApi),
        "acp-websocket" | "websocket" | "ws" => Ok(ServeTransport::AcpWebSocket),
        other => Err(usage_err(&format!(
            "Unknown serve transport: {other}. Use agents-api or acp-websocket."
        ))),
    }
}

/// The resolved serve plan (port of `LocalAgentServerPlan`, minus the optional
/// browser-console fields which are deferred).
struct ServerPlan {
    command: burin_tui_util::harn_driver::HarnBinary,
    program: PathBuf,
    pipeline: PathBuf,
    transport: ServeTransport,
    args: Vec<String>,
    cwd: String,
    api_key: Option<String>,
    metadata: Value,
    discovery_file: PathBuf,
    base_url: String,
    dry_run: bool,
    json: bool,
    warnings: Vec<String>,
}

fn create_server_plan(options: &ServeOptions, project_root: &str) -> Result<ServerPlan> {
    let harn_binary = find_harn_binary(project_root).ok_or_else(|| {
        anyhow!("Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
    })?;
    let pipeline = resolve_pipeline_path(options.pipeline.as_deref(), project_root)?;
    let bind = options
        .bind
        .clone()
        .unwrap_or_else(|| default_bind(options.transport).to_string());
    let public_url = resolve_public_url(options.transport, options.public_url.as_deref(), &bind);
    let env_api_key = std::env::var("HARN_SERVE_API_KEY")
        .ok()
        .filter(|v| !v.is_empty());
    let api_key = options.api_key.clone().or(env_api_key.clone());
    let auth_source = if options.api_key.is_some() {
        "api-key-flag"
    } else if env_api_key.is_some() {
        "env"
    } else {
        "none"
    };
    let host = host_from_bind(&bind);
    let loopback = is_loopback_host(&host);
    let mut warnings: Vec<String> = Vec::new();

    if !loopback {
        if options.no_auth {
            return Err(usage_err(
                "Cannot combine --no-auth with a non-loopback bind. Remove --no-auth to use \
                 authenticated non-loopback serving, or bind to 127.0.0.1 for local-only development.",
            ));
        }
        if api_key.is_none() {
            return Err(usage_err(
                "Non-loopback local agent servers require --api-key or HARN_SERVE_API_KEY. \
                 Use 127.0.0.1 for local-only development.",
            ));
        }
        warnings.push(format!(
            "Binding {bind} can expose the agent API beyond this machine; keep the token private.",
        ));
    }
    if loopback && options.no_auth {
        warnings.push("Auth disabled for loopback-only local agent server.".to_string());
    }

    let command_args = runtime_child_args(options, project_root, &bind, &pipeline);
    let program = std::env::current_exe().context("locate the Burin server runtime")?;

    let auth_required = api_key.is_some() && !options.no_auth;
    let control_capabilities = options.transport.control_capability_wire_names();
    let (openapi_url, live_attach, attach) = match options.transport {
        ServeTransport::AgentsApi => {
            let live_attach = json!({
                "available": false,
                "transport": "harn-agents-api-sse",
                "acp_url": Value::Null,
                "events_url": format!("{public_url}/v1/events/stream"),
                "sessions_url": format!("{public_url}/v1/sessions"),
                "workflow_trigger_runs_url": format!("{public_url}/v1/workflow-trigger-runs"),
                "controls_url": format!("{public_url}/v1"),
                "control_capabilities": control_capabilities,
                "auth_required": auth_required,
            });
            (
                json!(format!("{public_url}/openapi.json")),
                live_attach,
                json!({ "headless": format!("burin headless attach {public_url}") }),
            )
        }
        ServeTransport::AcpWebSocket => {
            let live_attach = json!({
                "available": false,
                "transport": "acp-websocket",
                "acp_url": public_url,
                "events_url": Value::Null,
                "sessions_url": Value::Null,
                "workflow_trigger_runs_url": Value::Null,
                "controls_url": Value::Null,
                "control_capabilities": control_capabilities,
                "auth_required": auth_required,
                "session_environment": options.session_environment.wire_name(),
            });
            (
                Value::Null,
                live_attach,
                json!({ "tui": format!("burin --acp-url {public_url}") }),
            )
        }
    };
    let metadata = json!({
        "base_url": public_url,
        "openapi_url": openapi_url,
        "bind": bind,
        "transport": options.transport.wire_name(),
        "project_root": project_root,
        "workspace_anchor": { "primary": project_root, "additional_roots": [] },
        "pipeline": pipeline.to_string_lossy(),
        "protocol_version": DEFAULT_PROTOCOL_VERSION,
        "web_url": Value::Null,
        "discovery_file": discovery_file_path(project_root).to_string_lossy(),
        "live_attach": live_attach,
        "auth": {
            "required": auth_required,
            "header": "Authorization: Bearer <token> or X-API-Key",
            "token": Value::Null,
            "source": auth_source,
        },
        "attach": attach,
    });

    Ok(ServerPlan {
        command: harn_binary,
        program,
        pipeline,
        transport: options.transport,
        args: command_args,
        cwd: project_root.to_string(),
        api_key: if auth_required { api_key } else { None },
        metadata,
        discovery_file: discovery_file_path(project_root),
        base_url: public_url,
        dry_run: options.dry_run,
        json: options.json,
        warnings,
    })
}

fn default_bind(transport: ServeTransport) -> &'static str {
    match transport {
        ServeTransport::AgentsApi => DEFAULT_API_BIND,
        ServeTransport::AcpWebSocket => DEFAULT_ACP_WS_BIND,
    }
}

fn resolve_public_url(transport: ServeTransport, public_url: Option<&str>, bind: &str) -> String {
    let default_scheme = match transport {
        ServeTransport::AgentsApi => "http",
        ServeTransport::AcpWebSocket => "ws",
    };
    let base = public_url
        .map(str::to_string)
        .or_else(|| default_public_url_for_bind(default_scheme, bind))
        .unwrap_or_default();
    let normalized = normalize_base_url(&base);
    match transport {
        ServeTransport::AgentsApi => normalized,
        ServeTransport::AcpWebSocket => acp_websocket_url(&normalized),
    }
}

/// Both transports run in a Burin runtime child so Burin's host answers the
/// session's host calls; a plain harn server would ask the client. The API
/// key travels in the environment, never argv.
fn runtime_child_args(
    options: &ServeOptions,
    project_root: &str,
    bind: &str,
    pipeline: &Path,
) -> Vec<String> {
    let mut command_args: Vec<String> = vec![
        "headless".into(),
        "--project".into(),
        project_root.into(),
        "serve".into(),
        "--runtime-child".into(),
        "--transport".into(),
        options.transport.wire_name().into(),
        "--bind".into(),
        bind.into(),
        "--pipeline".into(),
        pipeline.to_string_lossy().into_owned(),
    ];
    if options.transport == ServeTransport::AcpWebSocket {
        command_args.extend([
            "--session-environment".into(),
            options.session_environment.wire_name().into(),
        ]);
    }
    if options.no_auth {
        command_args.push("--no-auth".into());
    }
    if let Some(url) = &options.public_url {
        command_args.extend(["--public-url".into(), url.clone()]);
    }
    command_args
}

const ACP_WEBSOCKET_PATH: &str = "/acp";

fn acp_websocket_url(url: &str) -> String {
    let with_scheme = if let Some(rest) = url.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if let Some(rest) = url.strip_prefix("https://") {
        format!("wss://{rest}")
    } else {
        url.to_string()
    };
    if with_scheme.ends_with(ACP_WEBSOCKET_PATH) {
        with_scheme
    } else {
        format!("{with_scheme}{ACP_WEBSOCKET_PATH}")
    }
}

fn resolve_pipeline_path(pipeline: Option<&str>, project_root: &str) -> Result<PathBuf> {
    if let Some(pipeline) = pipeline {
        let path = PathBuf::from(pipeline);
        if path.is_absolute() {
            return Ok(path);
        }
        return Ok(Path::new(project_root).join(pipeline));
    }
    let dir = find_pipeline_dir(project_root).ok_or_else(|| {
        usage_err(&format!(
            "Burin pipeline directory not found. Searched: {}.",
            burin_tui_util::paths::pipelines_root_search_summary(Some(Path::new(project_root)))
        ))
    })?;
    Ok(dir.join("mode").join("auto.harn"))
}

/// Find the bundled pipelines dir.
///
/// This was the third hand-rolled copy of the same search order, and like the
/// driver's it never looked beside the executable (#6410). Resolution has one
/// owner now.
fn find_pipeline_dir(project_root: &str) -> Option<PathBuf> {
    burin_tui_util::paths::resolve_pipelines_root_in(Some(Path::new(project_root)))
}

fn discovery_file_path(project_root: &str) -> PathBuf {
    Path::new(project_root)
        .join(".burin")
        .join("local-agent-server.json")
}

/// Write the project-local discovery handle (port of `writeLocalAgentDiscovery`).
fn write_discovery(plan: &ServerPlan, pid: Option<u32>) -> Result<()> {
    let live_attach = plan
        .metadata
        .get("live_attach")
        .cloned()
        .unwrap_or(Value::Null);
    let payload = json!({
        "base_url": plan.base_url,
        "project_root": plan.metadata.get("project_root").cloned().unwrap_or(Value::Null),
        "protocol_version": DEFAULT_PROTOCOL_VERSION,
        "live_attach": live_attach,
        "pid": pid,
        "updated_at": now_iso(),
    });
    if let Some(project_root) = plan.discovery_file.parent().and_then(Path::parent) {
        burin_tui_util::burin_dir::ensure_project_burin_dir(project_root)
            .with_context(|| format!("create {}/.burin", project_root.display()))?;
    }
    let text = format!("{}\n", serde_json::to_string_pretty(&payload)?);
    write_private_atomic(&plan.discovery_file, text.as_bytes())
        .with_context(|| format!("write {}", plan.discovery_file.display()))
}

/// Remove the discovery handle if it still points at this server's base URL and
/// (when known) pid (port of `removeLocalAgentDiscovery`).
fn remove_discovery(plan: &ServerPlan, pid: Option<u32>) {
    let Ok(raw) = burin_tui_util::private_state::read_to_string(&plan.discovery_file) else {
        return;
    };
    let Ok(current) = serde_json::from_str::<Value>(&raw) else {
        return;
    };
    if current.get("base_url").and_then(Value::as_str) != Some(plan.base_url.as_str()) {
        return;
    }
    if let Some(pid) = pid {
        let current_pid = current.get("pid").and_then(Value::as_u64);
        if current_pid.is_some() && current_pid != Some(u64::from(pid)) {
            return;
        }
    }
    let _ = std::fs::remove_file(&plan.discovery_file);
}

/// Human-readable startup banner (port of `formatStartup`).
fn format_startup(plan: &ServerPlan) -> String {
    let m = &plan.metadata;
    let live_attach = m.get("live_attach");
    let attach = m.get("attach");
    let mut lines = vec![
        "Burin local agent server".to_string(),
        format!("Base URL: {}", str_field(m, "base_url")),
    ];
    if let Some(openapi_url) = m.get("openapi_url").and_then(Value::as_str) {
        lines.push(format!("OpenAPI:  {openapi_url}"));
    }
    if let Some(events_url) = live_attach
        .and_then(|l| l.get("events_url"))
        .and_then(Value::as_str)
    {
        lines.push(format!("Events:   {events_url}"));
    }
    if let Some(acp_url) = live_attach
        .and_then(|l| l.get("acp_url"))
        .and_then(Value::as_str)
    {
        lines.push(format!("ACP:      {acp_url}"));
    }
    if let Some(headless) = attach
        .and_then(|a| a.get("headless"))
        .and_then(Value::as_str)
    {
        lines.push(format!("Headless: {headless}"));
    }
    if let Some(tui) = attach.and_then(|a| a.get("tui")).and_then(Value::as_str) {
        lines.push(format!("TUI:      {tui}"));
    }
    lines.push(format!("Discover: {}", str_field(m, "discovery_file")));
    let auth_required = m
        .get("auth")
        .and_then(|a| a.get("required"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if auth_required {
        let header = m
            .get("auth")
            .and_then(|a| a.get("header"))
            .and_then(Value::as_str)
            .unwrap_or("");
        lines.push(format!("Auth:     {header}"));
    } else {
        lines.push("Auth:     local-only loopback server without token".to_string());
    }
    for warning in &plan.warnings {
        lines.push(format!("Warning: {warning}"));
    }
    lines.push(String::new());
    format!("{}\n", lines.join("\n"))
}

fn redact_sensitive_args(args: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut index = 0;
    while index < args.len() {
        if args[index] == "--api-key" && index + 1 < args.len() {
            out.push(args[index].clone());
            out.push("<redacted>".to_string());
            index += 1;
        } else if args[index].starts_with("--api-key=") {
            out.push("--api-key=<redacted>".to_string());
        } else {
            out.push(args[index].clone());
        }
        index += 1;
    }
    out
}

/// Build the headless `serve` metadata payload (port of `runServeHeadless`'s
/// `jsonPayload({ ...metadata, command, args, dry_run, warnings })`).
fn serve_headless_payload(plan: &ServerPlan) -> Value {
    let mut payload = plan.metadata.clone();
    if let Some(obj) = payload.as_object_mut() {
        obj.insert("command".to_string(), json!(plan.program.to_string_lossy()));
        if let (ServeTransport::AcpWebSocket, Some((name, value))) =
            (plan.transport, plan.command.launch_env())
        {
            obj.insert("env".to_string(), json!({ name: value.to_string_lossy() }));
        }
        obj.insert("args".to_string(), json!(redact_sensitive_args(&plan.args)));
        obj.insert("dry_run".to_string(), json!(plan.dry_run));
        obj.insert("warnings".to_string(), json!(plan.warnings));
    }
    payload
}

fn emit_startup_banner(plan: &ServerPlan, headless: bool, print_json: bool) {
    if headless || plan.json {
        let payload = if headless {
            serve_headless_payload(plan)
        } else {
            plan.metadata.clone()
        };
        print_value(&payload, print_json);
        return;
    }
    eprint!("{}", format_startup(plan));
}

/// Probe address for "is anyone listening on this bind?"
///
/// `0.0.0.0` / `::` are rewritten to loopback so a connect check can succeed
/// against a wildcard listener on this machine.
fn probe_bind_addr(bind: &str) -> Option<SocketAddr> {
    let host = host_from_bind(bind);
    let port: u16 = port_from_bind(bind)?.parse().ok()?;
    let probe = if host == "0.0.0.0" || host == "::" {
        "127.0.0.1".to_string()
    } else {
        host
    };
    (probe.as_str(), port).to_socket_addrs().ok()?.next()
}

fn tcp_connects(addr: SocketAddr) -> bool {
    TcpStream::connect_timeout(&addr, Duration::from_millis(50)).is_ok()
}

enum ListenWait {
    Listening,
    ChildExited(i32),
}

/// The harn child together with the operator-signal watch that owns its
/// lifetime (bc#6480).
///
/// Every wait on the child goes through [`SupervisedChild::poll`], so a
/// SIGINT/SIGTERM aimed at the wrapper reaches the child whether it lands
/// during bring-up or hours into serving. Dropping the value kills a child
/// that is still running, which covers a wrapper panic; the parent being
/// SIGKILLed is handled by the kernel on Linux (`PR_SET_PDEATHSIG`, set in
/// [`spawn_supervised`]) and is a known blind spot on macOS, which has no
/// equivalent.
struct SupervisedChild {
    child: Child,
    supervisor: ChildSupervisor,
}

enum ChildPoll {
    Running,
    Exited(i32),
}

impl SupervisedChild {
    fn id(&self) -> u32 {
        self.child.id()
    }

    /// One reap-or-forward step. The exit code reflects the operator's signal
    /// when one was observed, so `kill -TERM <wrapper>` reads back as 143 and
    /// not as whatever the child happened to die of.
    fn poll(&mut self) -> ChildPoll {
        if let Some(status) = self.child.try_wait().ok().flatten() {
            let code = match self.supervisor.observed() {
                Some(signal) => signal.exit_code(),
                None => status.code().unwrap_or_else(|| signal_exit_code(&status)),
            };
            return ChildPoll::Exited(code);
        }
        match self.supervisor.step() {
            ChildStep::Wait => {}
            ChildStep::Terminate => terminate_gracefully(&self.child),
            ChildStep::Kill => {
                let _ = self.child.kill();
            }
        }
        ChildPoll::Running
    }

    /// Block until the child is gone, honoring signals along the way.
    fn wait(&mut self) -> i32 {
        loop {
            match self.poll() {
                ChildPoll::Exited(code) => return code,
                ChildPoll::Running => std::thread::sleep(SUPERVISE_TICK),
            }
        }
    }
}

impl Drop for SupervisedChild {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

/// How often the wrapper checks on its child while serving. Steady state is
/// idle, so this is the ceiling on how late a forwarded stop can be.
const SUPERVISE_TICK: Duration = Duration::from_millis(50);

/// Ask the child to wind down. SIGTERM lets `harn serve api` close its
/// listener; `Child::kill` is SIGKILL and stays the escalation.
#[cfg(unix)]
fn terminate_gracefully(child: &Child) {
    // SAFETY: `child.id()` is a live pid this process spawned and has not yet
    // reaped (`try_wait` returned `None` on this same step), so it cannot have
    // been recycled to another process.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
}

#[cfg(not(unix))]
fn terminate_gracefully(child: &Child) {
    let _ = std::process::Command::new("taskkill")
        .args(["/PID", &child.id().to_string()])
        .status();
}

/// Spawn the child under supervision. Handlers are installed before the spawn
/// so no window exists in which a signal takes the wrapper down alone.
fn spawn_supervised(command: &mut Command) -> Result<SupervisedChild> {
    let supervisor = ChildSupervisor::install()?;
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::process::CommandExt as _;
        // SAFETY: `prctl` is async-signal-safe and touches only the child's
        // own process state between fork and exec.
        unsafe {
            command.pre_exec(|| {
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
                Ok(())
            });
        }
    }
    let child = command.spawn().context("spawn the harn server child")?;
    Ok(SupervisedChild { child, supervisor })
}

/// Wait until our child is listening, or until it exits.
///
/// A port that was already open before spawn is someone else's listener.
/// Treat that as "never ours" and only wait for the child to exit.
fn wait_for_our_listener(child: &mut SupervisedChild, bind: &str, inherited: bool) -> ListenWait {
    let addr = probe_bind_addr(bind);
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        if let ChildPoll::Exited(code) = child.poll() {
            return ListenWait::ChildExited(code);
        }
        if !inherited {
            if let Some(addr) = addr {
                if tcp_connects(addr) {
                    return ListenWait::Listening;
                }
            }
        }
        if Instant::now() >= deadline {
            let _ = child.child.kill();
            return ListenWait::ChildExited(child.wait());
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// `serve` entry point. Dry-run still prints the plan immediately. A live
/// start emits the success banner only after this process's child is
/// listening, so a bind failure cannot be preceded by `"warnings": []`.
/// `print_json` controls compact vs pretty for the JSON payload.
pub fn run_serve(
    project_root: &str,
    args: &PassthroughArgs,
    headless: bool,
    print_json: bool,
    explicit_trust: Option<TrustLevel>,
) -> i32 {
    if args.args.iter().any(|a| a == "--help" || a == "-h") {
        if headless {
            print_value(&json!({ "usage": serve_help().trim_end() }), print_json);
        } else {
            print!("{}", serve_help());
        }
        return exit::OK;
    }
    let options = match parse_serve_options(&args.args) {
        Ok(o) => o,
        Err(error) => return fail(&error, headless, "serve", print_json),
    };
    let mut plan = match create_server_plan(&options, project_root) {
        Ok(p) => p,
        Err(error) => return fail(&error, headless, "serve", print_json),
    };
    match explicit_trust {
        Some(TrustLevel::Untrusted) => plan.args.push("--workspace-as-data".into()),
        Some(TrustLevel::Trusted) => plan.args.push("--trust-workspace".into()),
        None => {}
    }

    if options.runtime_child {
        if options.dry_run {
            return fail(
                &usage_err("The runtime child requires a live API transport"),
                headless,
                "serve",
                print_json,
            );
        }
        let outcome = compile_server_pipeline(&plan).and_then(|()| {
            let config = burin_tui_engine::EngineConfig::from_process_with_budget(
                project_root,
                burin_tui_engine::BudgetConfig::resolve()?,
            )?
            .non_interactive();
            let transport = match options.transport {
                ServeTransport::AgentsApi => burin_tui_engine::LocalAgentTransport::AgentsApi {
                    public_url: options.public_url.clone(),
                },
                ServeTransport::AcpWebSocket => burin_tui_engine::LocalAgentTransport::AcpWebSocket {
                    path: ACP_WEBSOCKET_PATH.to_string(),
                    session_environment: options.session_environment.policy(),
                },
            };
            burin_tui_engine::run_local_agent_server(
                burin_tui_engine::LocalAgentServerOptions::new(
                    plan.pipeline.clone(),
                    str_field(&plan.metadata, "bind")
                        .parse()
                        .context("parse server bind address")?,
                    transport,
                    plan.api_key.clone(),
                )
                .with_host_config(burin_tui_host::HostConfig {
                    explicit_workspace_trust: explicit_trust,
                    hermetic_context: true,
                    ..burin_tui_host::HostConfig::default()
                }),
                config,
            )
        });
        return match outcome {
            Ok(()) => exit::OK,
            Err(error) => {
                eprintln!("Local agent server startup refused: {error:#}");
                exit::ERROR
            }
        };
    }

    if plan.dry_run {
        if headless || plan.json {
            print_value(&serve_headless_payload(&plan), print_json);
        } else {
            print!("{}", format_startup(&plan));
            println!(
                "Command: {} {}",
                plan.program.display(),
                redact_sensitive_args(&plan.args).join(" ")
            );
        }
        return exit::OK;
    }

    run_server_process(&mut plan, headless, print_json)
}

fn compile_server_pipeline(plan: &ServerPlan) -> Result<()> {
    let mut command = plan.command.command();
    command
        .arg("check")
        .arg(&plan.pipeline)
        .current_dir(&plan.cwd);
    let output =
        burin_tui_util::harn_driver::run_harn_child(&mut command, Some(Duration::from_secs(30)))
            .context("compile-check the agent pipeline before serving")?;
    anyhow::ensure!(
        output.status.success(),
        "Agent pipeline cannot start: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(())
}

/// Spawn the harn child, wait until it is listening (or exits), then emit the
/// success banner and write the discovery handle. A bind failure therefore
/// cannot be preceded by a success document, and no discovery file is left
/// behind. An operator stop aimed at this wrapper is forwarded to the child and
/// the child is reaped before we exit, so the port is free when we return
/// (bc#6480); sharing a process group only ever covered a terminal's Ctrl-C.
fn run_server_process(plan: &mut ServerPlan, headless: bool, print_json: bool) -> i32 {
    let bind = str_field(&plan.metadata, "bind");
    let inherited_listener = probe_bind_addr(bind).is_some_and(tcp_connects);

    let mut command = Command::new(&plan.program);
    command
        .args(&plan.args)
        .current_dir(&plan.cwd)
        .env("TERM", "dumb");
    command.env("HARN_PROJECT_ROOT", &plan.cwd);
    command.env("HARN_STATE_DIR", prepare_harn_state_dir(&plan.cwd));
    if let Some(key) = &plan.api_key {
        command.env("HARN_SERVE_API_KEY", key);
    }
    let mut child = match spawn_supervised(&mut command) {
        Ok(child) => child,
        Err(error) => {
            eprintln!("{error:#}");
            return exit::ERROR;
        }
    };
    match wait_for_our_listener(&mut child, bind, inherited_listener) {
        ListenWait::ChildExited(code) => code,
        ListenWait::Listening => {
            // Either transport's child self-checks Burin's host before listening.
            plan.metadata["live_attach"]["available"] = json!(true);
            let pid = Some(child.id());
            if let Err(error) = write_discovery(plan, pid) {
                eprintln!("Local agent discovery unavailable: {error}");
            }
            emit_startup_banner(plan, headless, print_json);
            let code = child.wait();
            remove_discovery(plan, pid);
            code
        }
    }
}

/// Exit code for a child that died of a signal we did not send.
#[cfg(unix)]
fn signal_exit_code(status: &std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    match status.signal() {
        Some(libc::SIGINT) => exit::SIGINT,
        Some(libc::SIGTERM) => exit::SIGTERM,
        Some(libc::SIGHUP) => exit::SIGHUP,
        Some(_) => exit::ERROR,
        None => exit::ERROR,
    }
}

#[cfg(not(unix))]
fn signal_exit_code(_status: &std::process::ExitStatus) -> i32 {
    exit::ERROR
}

#[cfg(test)]
mod control_capability_tests {
    use super::*;

    #[test]
    fn each_transport_advertises_its_typed_control_contract() {
        assert_eq!(
            ServeTransport::AgentsApi.control_capabilities(),
            &[
                ControlCapability::Prompt,
                ControlCapability::Cancel,
                ControlCapability::Steer,
                ControlCapability::PermissionResponse,
                ControlCapability::HitlResponse,
                ControlCapability::WorkspaceFiles,
                ControlCapability::WorkflowTriggerRuns,
                ControlCapability::SessionList,
                ControlCapability::SessionLoad,
                ControlCapability::SessionResume,
            ]
        );
        assert_eq!(
            ServeTransport::AcpWebSocket.control_capabilities(),
            &[
                ControlCapability::Prompt,
                ControlCapability::Cancel,
                ControlCapability::Steer,
                ControlCapability::PermissionResponse,
                ControlCapability::HitlResponse,
                ControlCapability::SessionList,
                ControlCapability::SessionLoad,
                ControlCapability::SessionResume,
            ]
        );
    }

    #[test]
    fn transport_specific_controls_do_not_leak_across_advertisements() {
        assert!(ServeTransport::AgentsApi
            .control_capabilities()
            .contains(&ControlCapability::WorkspaceFiles));
        assert!(!ServeTransport::AcpWebSocket
            .control_capabilities()
            .contains(&ControlCapability::WorkspaceFiles));
        assert!(ServeTransport::AgentsApi
            .control_capabilities()
            .contains(&ControlCapability::SessionResume));
        assert!(ServeTransport::AcpWebSocket
            .control_capabilities()
            .contains(&ControlCapability::SessionResume));
    }
}
