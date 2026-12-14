//! Harn children that die with the process that started them.
//!
//! The TUI starts `harn` children (session titles, notification summaries,
//! native subcommands, a connected service's streamed sign-in) through
//! `burin_tui_util::harn_driver`. A
//! plain child outlives a killed TUI (bc#9402). This runner spawns each one
//! under Harn's owner-death containment: a guardian holds a liveness pipe
//! whose only write end stays in this process, so the kernel closes it when
//! this process dies for any reason, SIGKILL included, and the guardian then
//! kills the child's process group. The guardian re-executes this binary, so
//! `main` must call `run_process_guardian_if_requested` first.

use std::collections::BTreeMap;
use std::io::{self, Read};
use std::path::PathBuf;
use std::process::{Command, Output};
use std::time::{Duration, Instant};

use burin_tui_util::harn_driver::{
    drain, ChildRunner, LaunchCredentials, ModelPipelineInvocation, ModelPipelineRunner,
    StreamingChild,
};
use harn_hostlib::process::{
    spawn_harn_with_parent_secrets, spawn_process, EnvMode, ExitStatus, OutputCapture,
    OwnerDeathPolicy, ProcessHandle, SecretHandoffSpawnError, SpawnSpec, WaitOutcome,
};

#[path = "harn_child_launch.rs"]
mod launch;

pub struct ContainedChildRunner;

impl ModelPipelineRunner for crate::ModelChildCapability {
    fn runtime(&self) -> io::Result<&burin_tui_util::harn_driver::CapturedModelRuntime> {
        self.captured_runtime()
    }
    fn run_model(&self, invocation: &ModelPipelineInvocation) -> io::Result<Output> {
        let command = invocation.command();
        let timeout = invocation.timeout();
        let admission = self.admit()?;
        let prepared = (|| {
            let cwd = command.get_current_dir().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "model helper has no captured project scope",
                )
            })?;
            if std::fs::canonicalize(cwd)? != std::fs::canonicalize(self.project_root())? {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "model helper cannot select a different engine project",
                ));
            }
            let (env, references) =
                launch::captured_model_environment(command, self).map_err(io::Error::other)?;
            let spec = contained_spec_over(env, command);
            let started = Instant::now();
            let timeout =
                timeout.ok_or_else(|| io::Error::other("model helper needs a deadline"))?;
            let handoff = if references.is_empty() {
                None
            } else {
                let provider = self.provider().ok_or_else(|| {
                    io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "captured provider is unavailable",
                    )
                })?;
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .map_err(io::Error::other)?;
                Some(runtime.block_on(async {
                    tokio::time::timeout(
                        timeout,
                        harn_vm::secrets::ParentSecretHandoff::capture(&*provider, references),
                    )
                    .await
                    .map_err(|_| {
                        io::Error::new(
                            io::ErrorKind::TimedOut,
                            "captured provider preparation timed out",
                        )
                    })?
                    .map_err(|_| {
                        io::Error::new(
                            io::ErrorKind::PermissionDenied,
                            "captured provider could not hand off the requested references",
                        )
                    })
                })?)
            };
            Ok::<_, io::Error>((spec, handoff, timeout.saturating_sub(started.elapsed())))
        })();
        let (spec, handoff, remaining) = match prepared {
            Ok(prepared) => prepared,
            Err(error) => {
                admission.settle();
                return Err(error);
            }
        };
        if self.cancelled() || remaining.is_zero() {
            admission.settle();
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "model helper admission retired",
            ));
        }
        let transfer_started = Instant::now();
        let mut handle = match handoff {
            Some(handoff) => {
                match spawn_harn_with_parent_secrets(spec, handoff, remaining, &|| self.cancelled())
                {
                    Ok(handle) => handle,
                    Err(error) => {
                        if matches!(error, SecretHandoffSpawnError::Refused { .. }) {
                            admission.settle();
                        }
                        return Err(io::Error::other(error));
                    }
                }
            }
            None => spawn_process(spec).map_err(io::Error::other)?,
        };
        let stdout = drain(handle.take_stdout());
        let stderr = drain(handle.take_stderr());
        let outcome = handle.wait_with_timeout(
            Some(remaining.saturating_sub(transfer_started.elapsed())),
            &|| self.cancelled(),
        )?;
        let stdout = stdout
            .join()
            .map_err(|_| io::Error::other("model helper output could not settle"))?;
        let stderr = stderr
            .join()
            .map_err(|_| io::Error::other("model helper diagnostics could not settle"))?;
        match outcome {
            WaitOutcome::Exited(status) => {
                // A nonzero guardian exit can also mean cleanup failed. It is
                // not authority to admit a replacement privacy configuration.
                // Windows reports the payload's exit, not a guardian's
                // complete cleanup verdict. Closing its job is not a receipt.
                if cfg!(unix) && status.code == Some(0) && status.signal.is_none() {
                    admission.settle();
                }
                Ok(Output {
                    status: std_exit_status(status),
                    stdout,
                    stderr,
                })
            }
            WaitOutcome::TimedOut(_) => Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "model helper timed out; shutdown remains unmeasured",
            )),
            WaitOutcome::Interrupted(_) => Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "model helper interrupted; shutdown remains unmeasured",
            )),
        }
    }
}

impl ChildRunner for ContainedChildRunner {
    fn run(
        &self,
        command: &mut Command,
        timeout: Option<Duration>,
        credentials: LaunchCredentials,
    ) -> io::Result<Output> {
        let mut handle =
            spawn_process(contained_spec(command, credentials)?).map_err(io::Error::other)?;
        let stdout = drain(handle.take_stdout());
        let stderr = drain(handle.take_stderr());
        let outcome = handle.wait_with_timeout(timeout, &|| false)?;
        let status = match outcome {
            WaitOutcome::Exited(status) => std_exit_status(status),
            WaitOutcome::TimedOut(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!(
                        "child did not finish within {}s",
                        timeout.unwrap_or_default().as_secs()
                    ),
                ))
            }
            WaitOutcome::Interrupted(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "child was interrupted",
                ))
            }
        };
        Ok(Output {
            status,
            stdout: stdout.join().unwrap_or_default(),
            stderr: stderr.join().unwrap_or_default(),
        })
    }

    fn spawn_streaming(
        &self,
        command: &mut Command,
        credentials: LaunchCredentials,
    ) -> io::Result<Box<dyn StreamingChild>> {
        let mut handle =
            spawn_process(contained_spec(command, credentials)?).map_err(io::Error::other)?;
        // Discarded, as a direct spawn's `Stdio::null()` would; drained so a
        // full pipe cannot stall the child.
        drop(drain(handle.take_stderr()));
        Ok(Box::new(ContainedStreamingChild(handle)))
    }
}

struct ContainedStreamingChild(Box<dyn ProcessHandle>);

impl StreamingChild for ContainedStreamingChild {
    fn take_stdout(&mut self) -> Option<Box<dyn Read + Send>> {
        self.0.take_stdout()
    }

    fn wait(&mut self) -> io::Result<std::process::ExitStatus> {
        self.0.wait().map(std_exit_status)
    }

    fn kill(&mut self) {
        self.0.killer().kill();
        let _ = self.0.wait();
    }
}

/// Prepare credentials once over the command's explicit workspace inputs,
/// then launch under owner-death containment with no ambient environment merge.
fn contained_spec(command: &Command, credentials: LaunchCredentials) -> io::Result<SpawnSpec> {
    let env = launch::environment(command, credentials).map_err(io::Error::other)?;
    Ok(contained_spec_over(env, command))
}

fn contained_spec_over(env: BTreeMap<String, String>, command: &Command) -> SpawnSpec {
    SpawnSpec {
        builtin: "burin_harn_child",
        program: command.get_program().to_string_lossy().into_owned(),
        args: command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect(),
        cwd: command.get_current_dir().map(PathBuf::from),
        env,
        env_remove: Vec::new(),
        env_mode: EnvMode::Replace,
        use_stdin: false,
        configure_process_group: true,
        owner_death: OwnerDeathPolicy::KillContainment,
        output_capture: OutputCapture::Pipe,
    }
}

#[cfg(unix)]
fn std_exit_status(status: ExitStatus) -> std::process::ExitStatus {
    use std::os::unix::process::ExitStatusExt;
    match (status.code, status.signal) {
        (Some(code), _) => std::process::ExitStatus::from_raw((code & 0xff) << 8),
        (None, Some(signal)) => std::process::ExitStatus::from_raw(signal & 0x7f),
        (None, None) => std::process::ExitStatus::from_raw(1 << 8),
    }
}

#[cfg(windows)]
fn std_exit_status(status: ExitStatus) -> std::process::ExitStatus {
    use std::os::windows::process::ExitStatusExt;
    std::process::ExitStatus::from_raw(status.code.unwrap_or(1) as u32)
}

#[cfg(test)]
#[path = "harn_child_tests.rs"]
mod tests;
