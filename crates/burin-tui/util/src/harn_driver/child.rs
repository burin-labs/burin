//! Running one Harn child process to completion.
//!
//! A bare `Command::output()` leaves the child running when the TUI dies. The
//! child is reparented to init, and a child blocked in a synchronous call (a
//! keychain read waiting on a prompt) never acts on the terminal's hangup, so
//! it runs forever (bc#9402). A host that can tie a child's life to its own
//! installs a [`ChildRunner`] once at startup. Without one, the command runs
//! directly: that is what the Harn-free fast-lane crates and unit tests get.

use std::io::{self, Read};
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::sync::{Arc, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

/// Which provider credentials a child receives from the host.
///
/// A host runner may prepare opaque credential references over the command's
/// project inputs. A child cannot access the host's in-memory provider, so only
/// a model-calling child requests resolved values. The runner remains bound by
/// the child's admitted environment and refuses unavailable resolution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LaunchCredentials {
    /// The prepared child environment, with opaque references preserved.
    Inherited,
    /// Resolve credentials exposed to this model-calling child.
    Resolved,
    /// An intentional connector credential operation with an explicitly
    /// selected persistent store. Model credentials remain withheld.
    ConnectorStore,
}

/// Runs a prepared command to completion and returns its captured output.
///
/// `timeout` bounds the wait; on expiry the runner kills the child and returns
/// an [`io::ErrorKind::TimedOut`] error. The child's stdin is the null device.
///
/// `spawn_streaming` starts a child whose stdout the caller reads as it
/// arrives; its stdin is the null device and its stderr is discarded.
pub trait ChildRunner: Send + Sync {
    fn run(
        &self,
        command: &mut Command,
        timeout: Option<Duration>,
        credentials: LaunchCredentials,
    ) -> io::Result<Output>;
    fn spawn_streaming(
        &self,
        command: &mut Command,
        credentials: LaunchCredentials,
    ) -> io::Result<Box<dyn StreamingChild>>;
}

/// Driver-owned model invocation. Only the pipeline driver can construct one,
/// after selecting its admitted helper and executable. Captured credential
/// authority cannot mutate it into an arbitrary command.
pub struct ModelPipelineInvocation {
    command: Command,
    timeout: Option<Duration>,
}

impl ModelPipelineInvocation {
    pub(super) fn new(command: Command, timeout: Option<Duration>) -> Self {
        Self { command, timeout }
    }

    pub fn command(&self) -> &Command {
        &self.command
    }
    pub fn timeout(&self) -> Option<Duration> {
        self.timeout
    }
}

/// Per-call engine authority for the driver's admitted model helpers.
pub trait ModelPipelineRunner: Send + Sync {
    fn runtime(&self) -> io::Result<&super::CapturedModelRuntime>;
    fn run_model(&self, invocation: &ModelPipelineInvocation) -> io::Result<Output>;
}

/// A running `harn` child the caller reads from while it runs.
pub trait StreamingChild: Send {
    /// The child's stdout, once.
    fn take_stdout(&mut self) -> Option<Box<dyn Read + Send>>;
    /// Block until the child exits.
    fn wait(&mut self) -> io::Result<ExitStatus>;
    /// Stop the child and its process group.
    fn kill(&mut self);
}

static RUNNER: OnceLock<Arc<dyn ChildRunner>> = OnceLock::new();

/// Install the process-wide runner. The first install wins; returns whether
/// this call installed it.
pub fn install_child_runner(runner: Arc<dyn ChildRunner>) -> bool {
    RUNNER.set(runner).is_ok()
}

/// Run a `harn` child to completion through the installed runner. Every host
/// call that waits on a `harn` child goes through here, so none of them can
/// outlive the host.
/// The child inherits the host's credentials as they are; see
/// [`run_harn_child_with`] for a child that calls a model.
pub fn run_harn_child(command: &mut Command, timeout: Option<Duration>) -> io::Result<Output> {
    run_harn_child_with(command, timeout, LaunchCredentials::Inherited)
}

/// [`run_harn_child`], choosing which credentials the child receives.
pub fn run_harn_child_with(
    command: &mut Command,
    timeout: Option<Duration>,
    credentials: LaunchCredentials,
) -> io::Result<Output> {
    match RUNNER.get() {
        Some(runner) => runner.run(command, timeout, credentials),
        None => DirectRunner.run(command, timeout, credentials),
    }
}

/// Start a `harn` child the caller streams from, through the installed
/// runner, so it cannot outlive the host either.
pub fn spawn_harn_child(command: &mut Command) -> io::Result<Box<dyn StreamingChild>> {
    spawn_harn_child_with(command, LaunchCredentials::Inherited)
}

/// Stream a child using the same explicit credential purpose as captured runs.
pub fn spawn_harn_child_with(
    command: &mut Command,
    credentials: LaunchCredentials,
) -> io::Result<Box<dyn StreamingChild>> {
    match RUNNER.get() {
        Some(runner) => runner.spawn_streaming(command, credentials),
        None => DirectRunner.spawn_streaming(command, credentials),
    }
}

struct DirectRunner;

struct DirectStreamingChild(Child);

impl StreamingChild for DirectStreamingChild {
    fn take_stdout(&mut self) -> Option<Box<dyn Read + Send>> {
        self.0
            .stdout
            .take()
            .map(|stdout| Box::new(stdout) as Box<dyn Read + Send>)
    }

    fn wait(&mut self) -> io::Result<ExitStatus> {
        self.0.wait()
    }

    fn kill(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl ChildRunner for DirectRunner {
    /// Without a host runner nothing was staged, so there is nothing to resolve.
    fn run(
        &self,
        command: &mut Command,
        timeout: Option<Duration>,
        _credentials: LaunchCredentials,
    ) -> io::Result<Output> {
        command.stdin(Stdio::null());
        let Some(timeout) = timeout else {
            return command.output();
        };
        let mut child = command
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let stdout = drain(child.stdout.take());
        let stderr = drain(child.stderr.take());
        let deadline = Instant::now() + timeout;
        let status = loop {
            if let Some(status) = child.try_wait()? {
                break status;
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!("child did not finish within {}s", timeout.as_secs()),
                ));
            }
            thread::sleep(Duration::from_millis(25));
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
        _credentials: LaunchCredentials,
    ) -> io::Result<Box<dyn StreamingChild>> {
        let child = command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        Ok(Box::new(DirectStreamingChild(child)))
    }
}

/// Read a pipe to its end on its own thread, so a full pipe cannot stall the
/// child while the caller waits on it.
pub fn drain(pipe: Option<impl Read + Send + 'static>) -> thread::JoinHandle<Vec<u8>> {
    thread::spawn(move || {
        let mut bytes = Vec::new();
        if let Some(mut pipe) = pipe {
            let _ = pipe.read_to_end(&mut bytes);
        }
        bytes
    })
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn a_bounded_child_that_overruns_is_killed_and_reported() {
        let started = Instant::now();
        let mut command = Command::new("sleep");
        command.arg("30");
        let error = DirectRunner
            .run(
                &mut command,
                Some(Duration::from_millis(200)),
                LaunchCredentials::Inherited,
            )
            .expect_err("the overrun is an error");
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_streamed_child_hands_over_its_stdout_and_exit_status() {
        let mut command = Command::new("sh");
        command.args(["-c", "printf progress; printf noise >&2; exit 3"]);
        let mut child = DirectRunner
            .spawn_streaming(&mut command, LaunchCredentials::Inherited)
            .expect("spawns");
        let mut stdout = String::new();
        child
            .take_stdout()
            .expect("stdout is piped")
            .read_to_string(&mut stdout)
            .expect("reads");
        assert_eq!(stdout, "progress");
        assert_eq!(child.wait().expect("waits").code(), Some(3));
    }

    #[test]
    fn a_bounded_child_keeps_its_output() {
        let mut command = Command::new("sh");
        command.args(["-c", "printf out; printf err >&2; exit 3"]);
        let output = DirectRunner
            .run(
                &mut command,
                Some(Duration::from_secs(10)),
                LaunchCredentials::Inherited,
            )
            .expect("runs");
        assert_eq!(output.stdout, b"out");
        assert_eq!(output.stderr, b"err");
        assert_eq!(output.status.code(), Some(3));
    }
}
