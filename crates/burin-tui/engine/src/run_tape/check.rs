//! The check of a Studio run: its own check command (`--verify-command`), run
//! in the run's workspace after the agent has stopped. It is not a task bank's
//! hidden grade, which the bank's Harn grader owns. Every branch of a
//! recording restores the same workspace path, so the run that owns the
//! workspace checks it before the next run can overwrite it.

use std::path::Path;
use std::time::{Duration, Instant};

use harn_hostlib::process::{
    default_spawner, EnvMode, OutputCapture, OwnerDeathPolicy, SpawnSpec, WaitOutcome,
};
use serde::Serialize;

/// `studio-check.log` beside the tape: everything the check printed.
pub const CHECK_LOG_FILE_NAME: &str = "studio-check.log";
const CHECK_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// The end of the check's output kept in the result, where most failures say why.
const OUTPUT_TAIL_BYTES: usize = 4096;

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CheckStatus {
    Passed,
    Failed,
    TimedOut,
    /// The check could not start; `output_tail` says why.
    Unstartable,
}

#[derive(Clone, Debug, Serialize)]
pub struct CheckResult {
    pub command: String,
    pub status: CheckStatus,
    pub exit_code: Option<i32>,
    pub check_ms: u64,
    pub output_tail: String,
}

/// Run `command` through the shell in `workspace`, writing its output to
/// `log_dir/studio-check.log` when there is a run directory.
pub fn run_check(command: &str, workspace: &Path, log_dir: Option<&Path>) -> CheckResult {
    let started = Instant::now();
    let finish = |status: CheckStatus, exit_code: Option<i32>, output: String| CheckResult {
        command: command.to_string(),
        status,
        exit_code,
        check_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
        output_tail: tail(&output),
    };
    let scratch = match tempfile::Builder::new()
        .prefix("burin-studio-check-")
        .tempdir()
    {
        Ok(dir) => dir,
        Err(error) => {
            return finish(
                CheckStatus::Unstartable,
                None,
                format!("no scratch directory for the check's output: {error}"),
            )
        }
    };
    let stdout_path = scratch.path().join("stdout");
    let stderr_path = scratch.path().join("stderr");
    // `OutputCapture::File` attaches pre-created files; it does not create them.
    for path in [&stdout_path, &stderr_path] {
        if let Err(error) = std::fs::File::create(path) {
            return finish(
                CheckStatus::Unstartable,
                None,
                format!("could not create the check's output file: {error}"),
            );
        }
    }
    // The check sees what the agent's own commands saw: the session
    // environment owner's child environment, without provider credentials.
    let env = match crate::run_authority::declared_session_environment(
        &crate::run_authority::host_runtime_environment_names(),
        &[],
    ) {
        Ok(declared) => declared.child_environment,
        Err(error) => {
            return finish(
                CheckStatus::Unstartable,
                None,
                format!("no environment for the check: {error:#}"),
            )
        }
    };
    let (program, flag) = if cfg!(windows) {
        ("cmd", "/C")
    } else {
        ("sh", "-c")
    };
    let spec = SpawnSpec {
        builtin: "burin_studio_check",
        program: program.to_string(),
        args: vec![flag.to_string(), command.to_string()],
        cwd: Some(workspace.to_path_buf()),
        env,
        env_remove: Vec::new(),
        env_mode: EnvMode::Replace,
        use_stdin: false,
        configure_process_group: true,
        owner_death: OwnerDeathPolicy::None,
        output_capture: OutputCapture::File {
            stdout_path: stdout_path.clone(),
            stderr_path: stderr_path.clone(),
        },
    };
    let outcome = default_spawner()
        .spawn(spec)
        .map_err(|e| e.to_string())
        .and_then(|mut handle| {
            let outcome = handle
                .wait_with_timeout(Some(CHECK_TIMEOUT), &|| false)
                .map_err(|e| e.to_string());
            if outcome.is_err() {
                handle.killer().kill();
            }
            outcome
        });
    let output = [&stdout_path, &stderr_path]
        .iter()
        .map(|path| std::fs::read_to_string(path).unwrap_or_default())
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    if let Some(dir) = log_dir {
        let _ = std::fs::write(dir.join(CHECK_LOG_FILE_NAME), &output);
    }
    match outcome {
        Ok(WaitOutcome::Exited(status)) if status.code == Some(0) => {
            finish(CheckStatus::Passed, Some(0), output)
        }
        Ok(WaitOutcome::Exited(status)) => finish(CheckStatus::Failed, status.code, output),
        Ok(WaitOutcome::TimedOut(_) | WaitOutcome::Interrupted(_)) => finish(
            CheckStatus::TimedOut,
            None,
            format!(
                "{output}\nThe check ran longer than {} minutes and was stopped.",
                CHECK_TIMEOUT.as_secs() / 60
            ),
        ),
        Err(error) => finish(
            CheckStatus::Unstartable,
            None,
            format!("the check could not run: {error}"),
        ),
    }
}

fn tail(text: &str) -> String {
    let text = text.trim_end();
    if text.len() <= OUTPUT_TAIL_BYTES {
        return text.to_string();
    }
    let mut start = text.len() - OUTPUT_TAIL_BYTES;
    while !text.is_char_boundary(start) {
        start += 1;
    }
    text[start..].to_string()
}
