//! Run commands inside the agent's own confinement and report what they could
//! reach, as `burin.sandbox_probe.v1`.
//!
//! This answers "why can't the agent see my tool" by measuring, not predicting.
//! An instrument that ran outside the sandbox and then guessed what the agent
//! would see had to copy the confinement rule, and its copy went stale: it kept
//! simulating a `HOME` relocation that Harn stopped doing (harn#7594) while the
//! real cause, read confinement of the user's install roots, went unreported
//! (bc#7534). Here the policy comes from [`run_capability_policy`], the same
//! constructor the prepared run and its build preflight use, and every command
//! goes through the spawn seam the run's own tools use, so the answer is the
//! run's.
//!
//! One call runs every check, so a caller that needs several answers pays for
//! one process, not one per tool.

use std::collections::BTreeMap;
use std::path::Path;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{json, Value};

use burin_tui_permissions::permission_policy::ADD_READ_ROOT_COMMAND;

use crate::compiler_wrapper::PushedPolicy;
use crate::run_authority::{
    declared_session_environment_with_launcher, host_runtime_environment_names,
    run_capability_policy,
};
use crate::EngineConfig;

pub const SANDBOX_PROBE_SCHEMA: &str = "burin.sandbox_probe.v1";

/// Longest any one check may run. A version probe answers in well under a
/// second; this bounds a hung tool, not a slow one.
const DEFAULT_CHECK_TIMEOUT: Duration = Duration::from_secs(20);

/// Output kept per stream, from the end, where a failing tool prints its cause.
const OUTPUT_TAIL_CHARS: usize = 4000;

/// The environment variables whose confined values decide whether a user's
/// installed tools are found. Reported as observed in a confined child, never
/// as predicted.
const OBSERVED_ENVIRONMENT: [&str; 6] = [
    "HOME",
    "PYTHONUSERBASE",
    "XDG_CACHE_HOME",
    "TMPDIR",
    "CARGO_TARGET_DIR",
    "UV_CACHE_DIR",
];

/// One question for the sandbox: run `argv`, and check whether `paths` can be
/// read. Either half may be empty. `env` is laid over the confined child's
/// environment for `argv` only, the way a verify command's own `VAR=value`
/// prefix is.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct SandboxProbeCheck {
    pub id: String,
    #[serde(default)]
    pub argv: Vec<String>,
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct SandboxProbeRequest {
    pub checks: Vec<SandboxProbeCheck>,
}

/// The remedy a person runs to let the agent read one directory, read only.
pub fn add_read_root_command(path: &str) -> String {
    #[cfg(windows)]
    let quoted = format!("\"{path}\"");
    #[cfg(not(windows))]
    let quoted = format!("'{}'", path.replace('\'', "'\\''"));
    format!("{ADD_READ_ROOT_COMMAND} {quoted}")
}

/// The read root that grants `path`: the path itself when it is a directory,
/// otherwise the directory holding it, since a read root is a directory.
fn read_root_for(path: &str) -> String {
    let path = Path::new(path);
    if path.is_dir() {
        return path.to_string_lossy().into_owned();
    }
    path.parent().unwrap_or(path).to_string_lossy().into_owned()
}

/// Run every check under the agent's confinement for `project_root`.
///
/// Never guesses. When the confinement cannot be installed, or the
/// environment a confined child would hold cannot be computed, every check is
/// reported `unmeasured` with the reason, which a caller must not read as
/// either visible or invisible.
pub fn probe_agent_sandbox(
    engine: &EngineConfig,
    project_root: &Path,
    request: &SandboxProbeRequest,
) -> Value {
    let project_root = project_root
        .canonicalize()
        .unwrap_or_else(|_| project_root.to_path_buf());
    let root_text = project_root.to_string_lossy().into_owned();
    let sandbox = crate::sandbox::sandbox_policy_report(&engine.sandbox);
    let policy = run_capability_policy(engine, &root_text, false);

    harn_vm::orchestration::push_execution_policy(policy);
    let _restore = PushedPolicy;

    let environment = match confined_child_environment(&engine.sandbox) {
        Ok(environment) => environment,
        Err(reason) => return unmeasured_report(&project_root, sandbox, request, &reason),
    };

    #[cfg(unix)]
    let shell = "/bin/sh";
    #[cfg(not(unix))]
    let shell = "sh";
    if let Err(error) = harn_vm::process_sandbox::std_command_for(shell, &[]) {
        let reason = format!("this machine cannot install the agent's sandbox: {error}");
        return unmeasured_report(&project_root, sandbox, request, &reason);
    }

    let observed = observe_environment(&project_root, &environment);
    let mut checks = Vec::new();
    let mut denied_roots: Vec<String> = Vec::new();
    let mut summary = Vec::new();
    for check in &request.checks {
        let timeout = check
            .timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(DEFAULT_CHECK_TIMEOUT);
        let run = (!check.argv.is_empty()).then(|| {
            let mut check_environment = environment.clone();
            check_environment.extend(check.env.clone());
            run_confined(&project_root, &check_environment, &check.argv, timeout)
        });
        if let Some(run) = &run {
            summary.push(run.summary_line(&check.id));
        }
        let mut paths = Vec::new();
        for path in &check.paths {
            let path = resolve_probe_path(&project_root, path);
            let host = host_readability(Path::new(&path));
            let sandbox = if host == "readable" {
                confined_readability(&project_root, &environment, &path)
            } else {
                "not_checked"
            };
            if host == "readable" && sandbox == "denied" {
                let root = read_root_for(&path);
                if !denied_roots.contains(&root) {
                    denied_roots.push(root);
                }
            }
            paths.push(json!({"path": path, "host": host, "sandbox": sandbox}));
        }
        checks.push(json!({
            "id": check.id,
            "argv": check.argv,
            "run": run.map(|run| run.to_json()),
            "paths": paths,
        }));
    }
    for root in &denied_roots {
        summary.push(format!(
            "The agent's sandbox cannot read {root}, which this machine can. To let the agent \
             read it (never write it): {}",
            add_read_root_command(root)
        ));
    }
    json!({
        "schema": SANDBOX_PROBE_SCHEMA,
        "project": root_text,
        "sandbox": sandbox,
        "confinement": {"state": "installed"},
        "environment": observed,
        "checks": checks,
        "denied_roots": denied_roots,
        "summary": summary,
    })
}

/// The report for a host that refused to build the agent's engine
/// configuration at all, usually because it cannot install the confinement
/// the resolved profile asks for. Same schema, nothing measured.
pub fn unmeasured_agent_sandbox_probe(
    project_root: &Path,
    request: &SandboxProbeRequest,
    reason: &str,
) -> Value {
    unmeasured_report(project_root, Value::Null, request, reason)
}

/// A supplied path, absolute. The confined child runs in `project_root`, so a
/// relative path means a path under it; resolving it here keeps the host check,
/// the confined check, and the remedy about the same directory.
fn resolve_probe_path(project_root: &Path, path: &str) -> String {
    if Path::new(path).is_absolute() {
        path.to_string()
    } else {
        project_root.join(path).to_string_lossy().into_owned()
    }
}

fn unmeasured_report(
    project_root: &Path,
    sandbox: Value,
    request: &SandboxProbeRequest,
    reason: &str,
) -> Value {
    let checks: Vec<Value> = request
        .checks
        .iter()
        .map(|check| {
            json!({
                "id": check.id,
                "argv": check.argv,
                "run": check.argv.first().map(|_| json!({"outcome": "unmeasured", "reason": reason})),
                "paths": check.paths.iter().map(|path| {
                    let path = resolve_probe_path(project_root, path);
                    json!({
                        "path": path,
                        "host": host_readability(Path::new(&path)),
                        "sandbox": "unmeasured",
                    })
                }).collect::<Vec<_>>(),
            })
        })
        .collect();
    json!({
        "schema": SANDBOX_PROBE_SCHEMA,
        "project": project_root.to_string_lossy(),
        "sandbox": sandbox,
        "confinement": {"state": "unmeasured", "reason": reason},
        "environment": Value::Null,
        "checks": checks,
        "denied_roots": [],
        "summary": [format!("Nothing was measured: {reason}")],
    })
}

/// The environment a child of the agent's session holds, as the owner of that
/// rule resolves it: admitted launcher values plus every grant, so a value
/// the session restates (the children's `env` secret chain) is the child's,
/// not the launcher's. Harn's spawn seam adds the workspace toolchain
/// variables on top, the same way it does for the agent's own tools. No
/// provider credential is admitted here, so none is granted in-process and
/// every one is withheld, as it is from the children of a real run.
///
/// The launcher carries the run's grant overlay, and Harn computes the
/// workspace variables with that launcher installed, so a cache variable the
/// grants keep is kept here exactly as Harn keeps it for the run.
fn confined_child_environment(
    sandbox: &crate::SandboxConfig,
) -> Result<BTreeMap<String, String>, String> {
    let unresolved = |error: &dyn std::fmt::Display| {
        format!("the agent's session environment could not be resolved: {error}")
    };
    let launcher = harn_vm::security::LauncherEnvironment::capture()
        .with_overlay(crate::transport::grant_launch_overlay(sandbox));
    let declared = declared_session_environment_with_launcher(
        &host_runtime_environment_names(),
        &[],
        &launcher,
        None,
    )
    .map_err(|error| unresolved(&error))?;
    let session = launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )
        .map_err(|error| unresolved(&error))?;
    let previous = harn_vm::stdlib::process::current_session_environment();
    harn_vm::stdlib::process::set_session_environment(Some(session));
    let workspace = harn_vm::process_sandbox::active_workspace_process_env();
    harn_vm::stdlib::process::set_session_environment(previous);
    let mut environment = declared.child_environment;
    environment.extend(workspace);
    Ok(environment)
}

struct ConfinedRun {
    outcome: &'static str,
    exit_code: Option<i32>,
    signal: Option<i32>,
    stdout: String,
    stderr: String,
    duration_ms: u64,
    error: Option<String>,
}

impl ConfinedRun {
    fn not_started(error: String) -> Self {
        Self {
            outcome: "not_started",
            exit_code: None,
            signal: None,
            stdout: String::new(),
            stderr: String::new(),
            duration_ms: 0,
            error: Some(error),
        }
    }

    fn succeeded(&self) -> bool {
        self.outcome == "exited" && self.exit_code == Some(0)
    }

    fn to_json(&self) -> Value {
        json!({
            "outcome": self.outcome,
            "success": self.succeeded(),
            "exit_code": self.exit_code,
            "signal": self.signal,
            "stdout": self.stdout,
            "stderr": self.stderr,
            "duration_ms": self.duration_ms,
            "error": self.error,
        })
    }

    fn summary_line(&self, id: &str) -> String {
        match (self.outcome, self.exit_code, self.signal) {
            ("exited", Some(0), _) => format!("{id}: runs inside the agent's sandbox."),
            ("exited", Some(code), _) => {
                format!("{id}: fails inside the agent's sandbox (exit {code}).")
            }
            ("exited", None, Some(signal)) => {
                format!("{id}: was killed by signal {signal} inside the agent's sandbox.")
            }
            ("timed_out", _, _) => format!("{id}: did not finish inside the agent's sandbox."),
            _ => format!(
                "{id}: could not start inside the agent's sandbox: {}",
                self.error.as_deref().unwrap_or("unknown reason")
            ),
        }
    }
}

/// Spawn `argv` through the seam the run's tools use, under the policy the
/// caller pushed. Output goes to files inside the project, which the run's
/// policy lets a child write; the user's temporary tree it may not.
fn run_confined(
    project_root: &Path,
    environment: &BTreeMap<String, String>,
    argv: &[String],
    timeout: Duration,
) -> ConfinedRun {
    let Some((program, args)) = argv.split_first() else {
        return ConfinedRun::not_started("the check named no command".to_string());
    };
    let scratch = match tempfile::Builder::new()
        .prefix(".burin-sandbox-probe-")
        .tempdir_in(project_root)
    {
        Ok(dir) => dir,
        Err(error) => {
            return ConfinedRun::not_started(format!(
                "could not create the probe's output directory: {error}"
            ))
        }
    };
    let stdout_path = scratch.path().join("stdout");
    let stderr_path = scratch.path().join("stderr");
    for path in [&stdout_path, &stderr_path] {
        if let Err(error) = std::fs::File::create(path) {
            return ConfinedRun::not_started(format!(
                "could not create the probe's output file: {error}"
            ));
        }
    }
    let spec = harn_hostlib::process::SpawnSpec {
        builtin: "burin_sandbox_probe",
        program: program.clone(),
        args: args.to_vec(),
        cwd: Some(project_root.to_path_buf()),
        env: environment.clone(),
        env_remove: Vec::new(),
        env_mode: harn_hostlib::process::EnvMode::Replace,
        use_stdin: false,
        configure_process_group: true,
        owner_death: harn_hostlib::process::OwnerDeathPolicy::None,
        output_capture: harn_hostlib::process::OutputCapture::File {
            stdout_path: stdout_path.clone(),
            stderr_path: stderr_path.clone(),
        },
    };
    let started = Instant::now();
    let mut handle = match harn_hostlib::process::default_spawner().spawn(spec) {
        Ok(handle) => handle,
        Err(error) => return ConfinedRun::not_started(error.to_string()),
    };
    let waited = handle.wait_with_timeout(Some(timeout), &|| false);
    let duration_ms = started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;
    let stdout = tail(&std::fs::read_to_string(&stdout_path).unwrap_or_default());
    let stderr = tail(&std::fs::read_to_string(&stderr_path).unwrap_or_default());
    match waited {
        Ok(harn_hostlib::process::WaitOutcome::Exited(status)) => ConfinedRun {
            outcome: "exited",
            exit_code: status.code,
            signal: status.signal,
            stdout,
            stderr,
            duration_ms,
            error: None,
        },
        Ok(_) => ConfinedRun {
            outcome: "timed_out",
            exit_code: None,
            signal: None,
            stdout,
            stderr,
            duration_ms,
            error: Some(format!("no exit within {} ms", timeout.as_millis())),
        },
        Err(error) => ConfinedRun {
            outcome: "not_started",
            exit_code: None,
            signal: None,
            stdout,
            stderr,
            duration_ms,
            error: Some(format!("could not wait on the probe: {error}")),
        },
    }
}

fn tail(text: &str) -> String {
    let count = text.chars().count();
    if count <= OUTPUT_TAIL_CHARS {
        return text.to_string();
    }
    text.chars().skip(count - OUTPUT_TAIL_CHARS).collect()
}

/// Whether this process, outside the sandbox, can read `path`.
fn host_readability(path: &Path) -> &'static str {
    let readable = if path.is_dir() {
        std::fs::read_dir(path).is_ok()
    } else if path.exists() {
        std::fs::File::open(path).is_ok()
    } else {
        return "missing";
    };
    if readable {
        "readable"
    } else {
        "unreadable"
    }
}

/// Whether a confined child can read `path`: list a directory, or read one
/// byte of a file, which is what a tool loading from it has to do.
#[cfg(unix)]
fn confined_readability(
    project_root: &Path,
    environment: &BTreeMap<String, String>,
    path: &str,
) -> &'static str {
    let argv = [
        "/bin/sh".to_string(),
        "-c".to_string(),
        r#"if [ -d "$1" ]; then /bin/ls "$1" >/dev/null; else /usr/bin/head -c 1 "$1" >/dev/null; fi"#
            .to_string(),
        "burin-sandbox-probe".to_string(),
        path.to_string(),
    ];
    let run = run_confined(project_root, environment, &argv, DEFAULT_CHECK_TIMEOUT);
    match (run.outcome, run.exit_code) {
        ("exited", Some(0)) => "readable",
        ("exited", Some(127)) => "unmeasured",
        ("exited", Some(_)) => "denied",
        _ => "unmeasured",
    }
}

#[cfg(not(unix))]
fn confined_readability(
    _project_root: &Path,
    _environment: &BTreeMap<String, String>,
    _path: &str,
) -> &'static str {
    "unmeasured"
}

/// The values a confined child actually holds for [`OBSERVED_ENVIRONMENT`],
/// read back from one, with `null` for a variable it does not hold.
#[cfg(unix)]
fn observe_environment(project_root: &Path, environment: &BTreeMap<String, String>) -> Value {
    let mut argv = vec![
        "/bin/sh".to_string(),
        "-c".to_string(),
        r#"for n in "$@"; do if v=$(/usr/bin/printenv "$n"); then printf '%s=%s\n' "$n" "$v"; fi; done; printf '__burin_probe_complete__=1\n'"#
            .to_string(),
        "burin-sandbox-probe".to_string(),
    ];
    argv.extend(OBSERVED_ENVIRONMENT.iter().map(|name| name.to_string()));
    let run = run_confined(project_root, environment, &argv, DEFAULT_CHECK_TIMEOUT);
    if !run.succeeded() {
        return json!({"state": "unmeasured", "reason": run.summary_line("env")});
    }
    parse_observed_environment(&run.stdout)
}

#[cfg(unix)]
fn parse_observed_environment(stdout: &str) -> Value {
    let held: BTreeMap<&str, &str> = stdout
        .lines()
        .filter_map(|line| line.split_once('='))
        .collect();
    if held.get("__burin_probe_complete__") != Some(&"1") {
        return json!({"state": "unmeasured", "reason": "confined environment receipt was incomplete"});
    }
    let mut observed = serde_json::Map::new();
    observed.insert("state".to_string(), json!("observed"));
    for name in OBSERVED_ENVIRONMENT {
        observed.insert(name.to_string(), json!(held.get(name)));
    }
    Value::Object(observed)
}

#[cfg(not(unix))]
fn observe_environment(_project_root: &Path, _environment: &BTreeMap<String, String>) -> Value {
    json!({"state": "unmeasured", "reason": "no POSIX shell to read the environment back"})
}

#[cfg(test)]
#[path = "sandbox_probe_tests.rs"]
mod tests;
