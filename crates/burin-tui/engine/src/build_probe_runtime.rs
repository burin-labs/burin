//! Per-preparation process and time inputs for compiler and linker probes.

use std::io::{Read, Seek};
use std::process::{Command, Output, Stdio};
use std::sync::Arc;
use std::time::Duration;

use harn_vm::clock::{Clock, RealClock};

pub(crate) const BUILD_PROBE_TIMEOUT: Duration = Duration::from_secs(30);

pub(crate) enum CargoProbeError {
    TimedOut,
    Interrupted,
    Failed(String),
}

pub(crate) trait CargoProbeRunner: Send + Sync {
    fn run(&self, command: Command, timeout: Duration) -> Result<Output, CargoProbeError>;
}

pub(crate) struct BuildProbeRuntime {
    pub clock: Arc<dyn Clock>,
    pub cargo: Arc<dyn CargoProbeRunner>,
    pub spawner: Arc<dyn harn_hostlib::process::ProcessSpawner>,
}

impl Default for BuildProbeRuntime {
    fn default() -> Self {
        Self {
            clock: RealClock::arc(),
            cargo: Arc::new(NativeCargoProbe),
            spawner: harn_hostlib::process::default_spawner(),
        }
    }
}

impl BuildProbeRuntime {
    pub fn started(&self) -> i64 {
        self.clock.monotonic_ms()
    }

    pub fn elapsed(&self, started: i64) -> Duration {
        Duration::from_millis(harn_vm::clock::elapsed_ms(
            self.clock.monotonic_ms(),
            started,
        ))
    }
}

pub(crate) struct BuildProbeContext<'a> {
    pub environment: &'a std::collections::BTreeMap<String, String>,
    pub runtime: &'a BuildProbeRuntime,
}

struct NativeCargoProbe;

impl CargoProbeRunner for NativeCargoProbe {
    fn run(&self, mut command: Command, timeout: Duration) -> Result<Output, CargoProbeError> {
        let failed = |error: std::io::Error| CargoProbeError::Failed(error.to_string());
        let project = command.get_current_dir().ok_or_else(|| {
            CargoProbeError::Failed("compiler probe has no project directory".to_string())
        })?;
        // Files cannot leave a pipe reader blocked after a descendant inherits
        // Cargo's output. Harn owns process-tree termination on timeout.
        let stdout = tempfile::tempfile_in(project).map_err(failed)?;
        let stderr = tempfile::tempfile_in(project).map_err(failed)?;
        command
            .stdin(Stdio::null())
            .stdout(stdout.try_clone().map_err(failed)?)
            .stderr(stderr.try_clone().map_err(failed)?);
        harn_vm::op_interrupt::configure_kill_group(&mut command);
        #[cfg(windows)]
        let mut child = process_wrap::std::CommandWrap::from(command)
            .wrap(process_wrap::std::JobObject)
            .spawn()
            .map_err(failed)?;
        #[cfg(not(windows))]
        let mut child = command.spawn().map_err(failed)?;
        #[cfg(windows)]
        // SAFETY: only the waiter accesses the native child. The Job Object
        // remains responsible for its entire process tree.
        let direct_child = unsafe { child.try_inner_child_mut() }.ok_or_else(|| {
            CargoProbeError::Failed("cargo's process wrapper exposed no native child".to_string())
        })?;
        #[cfg(not(windows))]
        let direct_child = &mut child;
        let waited = harn_vm::op_interrupt::wait_child_interruptible(direct_child, Some(timeout));
        #[cfg(windows)]
        if !matches!(&waited, Ok(harn_vm::op_interrupt::ChildWait::Exited(_))) {
            child.kill().map_err(failed)?;
        }
        let status = match waited {
            Ok(harn_vm::op_interrupt::ChildWait::Exited(status)) => status,
            Ok(harn_vm::op_interrupt::ChildWait::TimedOut(_)) => {
                return Err(CargoProbeError::TimedOut);
            }
            Ok(harn_vm::op_interrupt::ChildWait::Interrupted(_, _)) => {
                return Err(CargoProbeError::Interrupted);
            }
            Err(error) => {
                #[cfg(not(windows))]
                harn_vm::op_interrupt::terminate_child_group(&mut child);
                return Err(failed(error));
            }
        };
        let read = |mut file: std::fs::File| -> Result<Vec<u8>, CargoProbeError> {
            file.rewind().map_err(failed)?;
            let mut bytes = Vec::new();
            file.read_to_end(&mut bytes).map_err(failed)?;
            Ok(bytes)
        };
        Ok(Output {
            status,
            stdout: read(stdout)?,
            stderr: read(stderr)?,
        })
    }
}
