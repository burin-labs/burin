//! Shared Ollama command helper.
//!
//! The interactive `/ollama` command is an operator surface for inspecting the
//! local Ollama CLI/server and unloading running models. The helper is kept in
//! `burin-tui-util` so future headless diagnostics can reuse the same binary
//! resolution, endpoint probing, and notice rendering without growing another
//! local-runtime implementation.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use crate::text::strip_ansi;

/// Env var that overrides the Ollama endpoint used by the CLI and server.
pub const HOST_ENV: &str = "OLLAMA_HOST";
/// Env var that overrides the `ollama` executable path.
pub const BINARY_ENV: &str = "BURIN_OLLAMA_BINARY";
/// Default Ollama endpoint from the CLI help text.
pub const DEFAULT_HOST: &str = "127.0.0.1:11434";

const DEFAULT_PORT: u16 = 11434;
const PROBE_TIMEOUT: Duration = Duration::from_millis(750);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OllamaStatus {
    pub host: String,
    pub reachable: bool,
    pub binary_path: Option<PathBuf>,
    pub version: Option<String>,
    pub version_error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OllamaCliRun {
    pub action: String,
    pub argv: Vec<String>,
    pub status_code: i32,
    pub stdout: String,
    pub stderr: String,
}

pub fn usage() -> String {
    "Usage: /ollama [status|list|ps|unload <model>|stop <model>]".to_string()
}

pub fn host(environment: &dyn Fn(&str) -> Option<String>) -> String {
    environment(HOST_ENV)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_HOST.to_string())
}

pub fn host_port(endpoint: &str) -> Option<(String, u16)> {
    crate::local_endpoint::host_port(endpoint, DEFAULT_PORT)
}

pub fn is_reachable(endpoint: &str) -> bool {
    crate::local_endpoint::is_reachable(endpoint, DEFAULT_PORT, PROBE_TIMEOUT)
}

pub fn binary_path(
    project_root: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Option<PathBuf> {
    if let Some(raw) = environment(BINARY_ENV)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
    {
        let path = PathBuf::from(raw);
        let resolved = if path.is_absolute() {
            path
        } else {
            Path::new(project_root).join(path)
        };
        return resolved.is_file().then_some(resolved);
    }
    find_on_path(environment, "ollama")
}

pub fn status(project_root: &str) -> OllamaStatus {
    let environment = |key: &str| std::env::var(key).ok();
    status_with(project_root, &environment)
}

pub fn status_with(
    project_root: &str,
    environment: &dyn Fn(&str) -> Option<String>,
) -> OllamaStatus {
    let host = host(environment);
    let binary_path = binary_path(project_root, environment);
    let (version, version_error) = match binary_path.as_ref() {
        Some(binary) => match run_cli_binary(project_root, binary, &["--version"], environment) {
            Ok(run) => {
                let output = first_non_empty(&run.stdout, &run.stderr);
                if output.is_empty() {
                    (None, None)
                } else {
                    (Some(output.to_string()), None)
                }
            }
            Err(error) => (None, Some(error)),
        },
        None => (None, None),
    };
    OllamaStatus {
        host: host.clone(),
        reachable: is_reachable(&host),
        binary_path,
        version,
        version_error,
    }
}

pub fn render_status(status: &OllamaStatus) -> String {
    let mut lines = vec![
        format!(
            "Ollama: {}",
            if status.reachable {
                "reachable"
            } else {
                "not reachable"
            }
        ),
        format!("Host: {}", status.host),
    ];

    match &status.binary_path {
        Some(path) => lines.push(format!("CLI: {}", path.display())),
        None => lines.push(format!("CLI: not found (set {BINARY_ENV} to override)")),
    }
    if let Some(version) = &status.version {
        lines.push(format!("Version: {version}"));
    } else if let Some(error) = &status.version_error {
        lines.push(format!("Version check failed: {error}"));
    }

    if status.binary_path.is_some() {
        lines.push("Actions: /ollama list|ps|unload <model>|status".to_string());
    } else {
        lines.push("Install Ollama or set BURIN_OLLAMA_BINARY before list/unload.".to_string());
    }
    if !status.reachable {
        lines.push(
            "Start Ollama with `ollama serve` if the app is not already running.".to_string(),
        );
    }
    lines.join("\n")
}

pub fn run_command(project_root: &str, args: &[String]) -> Result<String, String> {
    let environment = |key: &str| std::env::var(key).ok();
    run_command_with(project_root, args, &environment)
}

pub fn run_command_with(
    project_root: &str,
    args: &[String],
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<String, String> {
    match args.first().map(String::as_str) {
        None | Some("status" | "inspect") => {
            Ok(render_status(&status_with(project_root, environment)))
        }
        Some("list" | "ls") => {
            let run = run_cli(project_root, "list", &["list"], environment)?;
            Ok(render_cli_run(&run))
        }
        Some("ps" | "running") => {
            let run = run_cli(project_root, "ps", &["ps"], environment)?;
            Ok(render_cli_run(&run))
        }
        Some("unload" | "stop") => {
            let Some(model) = args
                .get(1)
                .map(String::as_str)
                .filter(|value| !value.is_empty())
            else {
                return Err("Usage: /ollama unload <model>".to_string());
            };
            if args.len() != 2 {
                return Err("Usage: /ollama unload <model>".to_string());
            }
            let run = run_cli(project_root, "unload", &["stop", model], environment)?;
            Ok(render_cli_run(&run))
        }
        Some(_) => Err(usage()),
    }
}

pub fn render_cli_run(run: &OllamaCliRun) -> String {
    let mut lines = vec![format!("ollama {} completed.", run.action)];
    if !run.stdout.trim().is_empty() {
        lines.push(run.stdout.clone());
    }
    if !run.stderr.trim().is_empty() {
        lines.push(run.stderr.clone());
    }
    lines.join("\n")
}

fn run_cli(
    project_root: &str,
    action: &str,
    argv: &[&str],
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<OllamaCliRun, String> {
    let binary = binary_path(project_root, environment).ok_or_else(|| {
        format!("Ollama binary not found. Install Ollama or set {BINARY_ENV}=/path/to/ollama.")
    })?;
    let run = run_cli_binary(project_root, &binary, argv, environment)?;
    let run = OllamaCliRun {
        action: action.to_string(),
        argv: argv.iter().map(|arg| arg.to_string()).collect(),
        ..run
    };
    if run.status_code == 0 {
        Ok(run)
    } else {
        Err(format_cli_failure(&binary, &run))
    }
}

fn run_cli_binary(
    project_root: &str,
    binary: &Path,
    argv: &[&str],
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<OllamaCliRun, String> {
    let mut command = Command::new(binary);
    command.args(argv).current_dir(project_root);
    if let Some(host) = environment(HOST_ENV) {
        command.env(HOST_ENV, host);
    }
    let output = command.output().map_err(|error| {
        format!(
            "failed to run {} {}: {error}",
            binary.display(),
            argv.join(" ")
        )
    })?;
    Ok(OllamaCliRun {
        action: argv.first().copied().unwrap_or("status").to_string(),
        argv: argv.iter().map(|arg| arg.to_string()).collect(),
        status_code: output.status.code().unwrap_or(-1),
        stdout: strip_ansi(&String::from_utf8_lossy(&output.stdout))
            .trim_end()
            .to_string(),
        stderr: strip_ansi(&String::from_utf8_lossy(&output.stderr))
            .trim_end()
            .to_string(),
    })
}

fn format_cli_failure(binary: &Path, run: &OllamaCliRun) -> String {
    let mut message = format!(
        "{} {} exited with status {}",
        binary.display(),
        run.argv.join(" "),
        run.status_code
    );
    let detail = first_non_empty(&run.stderr, &run.stdout);
    if !detail.is_empty() {
        message.push_str(": ");
        message.push_str(detail);
    }
    message
}

fn first_non_empty<'a>(left: &'a str, right: &'a str) -> &'a str {
    let left = left.trim();
    if left.is_empty() {
        right.trim()
    } else {
        left
    }
}

pub(crate) fn find_on_path(
    environment: &dyn Fn(&str) -> Option<String>,
    binary: &str,
) -> Option<PathBuf> {
    let path = environment("PATH").or_else(|| std::env::var("PATH").ok())?;
    for dir in std::env::split_paths(&path) {
        for candidate in executable_candidates(binary) {
            let path = dir.join(candidate);
            if path.is_file() {
                return Some(path);
            }
        }
    }
    None
}

fn executable_candidates(binary: &str) -> Vec<String> {
    #[cfg(windows)]
    {
        let pathext = std::env::var("PATHEXT").unwrap_or_else(|_| ".EXE;.BAT;.CMD".to_string());
        let mut candidates = vec![binary.to_string()];
        candidates.extend(
            pathext
                .split(';')
                .filter(|ext| !ext.trim().is_empty())
                .map(|ext| format!("{binary}{ext}")),
        );
        candidates
    }
    #[cfg(not(windows))]
    {
        vec![binary.to_string()]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    fn executable_temp_dir() -> tempfile::TempDir {
        // Prefer the crate target tree over `$TMPDIR`: some CI hosts mount the
        // system temp as `noexec`, which makes the fake `ollama` shim unrunnable
        // and collapses this test into a false "version missing" failure.
        let target_tmp = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../target/tmp");
        let _ = std::fs::create_dir_all(&target_tmp);
        tempfile::Builder::new()
            .prefix("local-ollama-")
            .tempdir_in(&target_tmp)
            .or_else(|_| tempfile::Builder::new().prefix("local-ollama-").tempdir())
            .expect("executable temp dir")
    }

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

    #[test]
    fn host_defaults_and_parses_port() {
        assert_eq!(host(&env_from(&[])), DEFAULT_HOST);
        assert_eq!(
            host_port("http://127.0.0.1:11435"),
            Some(("127.0.0.1".to_string(), 11435))
        );
        assert_eq!(
            host_port("localhost"),
            Some(("localhost".to_string(), DEFAULT_PORT))
        );
    }

    #[test]
    fn binary_path_prefers_override_and_resolves_relative_to_project() {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let fake = dir.path().join("bin").join("ollama");
        std::fs::create_dir_all(fake.parent().expect("parent")).expect("bin dir");
        std::fs::write(&fake, "").expect("fake binary");
        assert_eq!(
            binary_path(
                dir.path().to_str().expect("utf8"),
                &env_from(&[(BINARY_ENV, "bin/ollama")])
            ),
            Some(fake)
        );
    }

    #[test]
    fn status_renders_missing_binary_guidance() {
        let status = status_with(
            "/definitely-missing-repo",
            &env_from(&[(HOST_ENV, "127.0.0.1:1"), ("PATH", "")]),
        );
        let notice = render_status(&status);
        assert!(notice.contains("Ollama: not reachable"));
        assert!(notice.contains("Host: 127.0.0.1:1"));
        assert!(notice.contains("CLI: not found"));
        assert!(notice.contains(BINARY_ENV));
    }

    #[test]
    fn unload_requires_exactly_one_model() {
        let err = run_command_with("/tmp", &["unload".to_string()], &env_from(&[]))
            .expect_err("missing model must fail");
        assert_eq!(err, "Usage: /ollama unload <model>");
        let err = run_command_with(
            "/tmp",
            &["unload".to_string(), "a".to_string(), "b".to_string()],
            &env_from(&[]),
        )
        .expect_err("extra args must fail");
        assert_eq!(err, "Usage: /ollama unload <model>");
    }

    #[cfg(unix)]
    #[test]
    fn list_ps_and_unload_use_configured_binary() {
        let dir = executable_temp_dir();
        let fake = dir.path().join("ollama");
        let capture = dir.path().join("args.txt");
        crate::test_exec::publish_shell_stub(
            &fake,
            &format!(
                "echo \"$@\" >> '{}'\n\
                 case \"$1\" in\n\
                   --version) echo 'ollama version is 0.11.8' ;;\n\
                   list) echo 'NAME ID SIZE' ;;\n\
                   ps) echo 'NAME ID PROCESSOR' ;;\n\
                   stop) echo \"stopped $2\" ;;\n\
                   *) echo 'bad command' >&2; exit 7 ;;\n\
                 esac\n",
                capture.display()
            ),
        );
        let project_root = dir.path().to_str().expect("utf8");
        let env = env_from(&[
            (BINARY_ENV, fake.to_str().expect("utf8")),
            (HOST_ENV, "127.0.0.1:1"),
        ]);

        let status = run_command_with(project_root, &[], &env).expect("status");
        assert!(
            status.contains("Version: ollama version is 0.11.8"),
            "status output should use the configured fake binary, got:\n{status}"
        );
        let list = run_command_with(project_root, &["list".to_string()], &env).expect("list");
        assert!(list.contains("ollama list completed."));
        assert!(list.contains("NAME ID SIZE"));
        let ps = run_command_with(project_root, &["ps".to_string()], &env).expect("ps");
        assert!(ps.contains("NAME ID PROCESSOR"));
        let unload = run_command_with(
            project_root,
            &["unload".to_string(), "devstral-small-2:24b".to_string()],
            &env,
        )
        .expect("unload");
        assert!(unload.contains("stopped devstral-small-2:24b"));

        let captured = std::fs::read_to_string(capture).expect("captured args");
        assert!(captured.contains("--version"));
        assert!(captured.contains("list"));
        assert!(captured.contains("ps"));
        assert!(captured.contains("stop devstral-small-2:24b"));
    }
}
