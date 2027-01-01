//! Capture the process's file descriptor 2 while the TUI owns the terminal
//! (`#8980`).
//!
//! Harn is linked in-process, so anything it writes through its stdio facade
//! goes to *this* process's fd 2. While ratatui holds the terminal that lands
//! in the live cell grid at the cursor, which parks just past the composer's
//! `> ` gutter. Worse, it stays there: ratatui's flush diffs its own two
//! buffers and emits only changed cells, so a write it never saw is never
//! repainted. A row the person types into is replaced by a diagnostic for the
//! rest of the turn.
//!
//! [`configure_harn_event_sinks`] already silences Harn's *structured*
//! log events for the same reason. The stdio facade is a second path to the
//! same descriptor and is not covered by it, which is why one warning still
//! reached the screen. Clearing one more sink would leave the next writer to
//! rediscover this, so the capture is at the descriptor: for the lifetime of
//! the terminal takeover nothing in this process can write to the real fd 2.
//!
//! What it is not: a way to discard diagnostics. Every captured line is
//! forwarded to the diagnostics log, tagged with its source, so the text the
//! person would have seen is still recoverable after the session.
//!
//! [`configure_harn_event_sinks`]: burin_tui_engine

use std::fs::OpenOptions;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use burin_tui_util::{paths, session_title::TitleGenerationFailure};

/// The diagnostics log used by both stderr capture and direct product notes.
pub fn diagnostics_log_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join("runtime-notes.log"))
}

/// Append a fixed, secret-safe session-title failure reason without relying on
/// process stderr capture or on the lifetime of the interactive terminal.
pub fn record_title_failure(reason: &TitleGenerationFailure) -> io::Result<()> {
    let path = diagnostics_log_path()
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Burin home is not available"))?;
    append_title_failure_to(&path, reason)
}

fn append_title_failure_to(path: &Path, reason: &TitleGenerationFailure) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = OpenOptions::new().create(true).append(true).open(path)?;
    append_tagged_line(&mut file, "session title", &reason.diagnostic())?;
    file.flush()
}

/// Append one complete tagged line. Shared by direct notes and captured stderr.
fn append_tagged_line(file: &mut impl Write, source: &str, line: &str) -> io::Result<()> {
    let record = format!("[{source}] {}\n", line.trim_end_matches('\r'));
    file.write_all(record.as_bytes())
}

#[cfg(unix)]
mod imp {
    use std::fs::{File, OpenOptions};
    use std::io::{BufRead, BufReader, Write};
    use std::os::fd::{FromRawFd, RawFd};
    use std::panic;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicI32, Ordering};
    use std::sync::{Arc, Mutex};
    use std::thread::JoinHandle;

    use super::append_tagged_line;

    /// Marks every forwarded line so a reader of the log can tell a line the
    /// linked runtime wrote from one this process logged deliberately.
    pub const SOURCE_TAG: &str = "runtime stderr";

    /// The last line teardown writes into the pipe. The reader stops here
    /// rather than at EOF, which a process that inherited fd 2 withholds for
    /// as long as it lives.
    const END_OF_CAPTURE: &[u8] = b"\0burin: end of captured stderr";

    /// The descriptor the panic hook restores onto fd 2. `-1` means no capture
    /// is installed, which is also the state the hook leaves behind.
    ///
    /// A plain atomic rather than a lock: the hook runs while the process is
    /// unwinding, possibly from another thread, and must not be able to block.
    static SAVED_STDERR: AtomicI32 = AtomicI32::new(-1);

    /// Restore the real fd 2, if a capture installed one.
    ///
    /// Idempotent and safe to call from a panic hook: it takes the saved
    /// descriptor, so a second call is a no-op and the two `dup2` calls cannot
    /// race onto the same fd.
    pub fn restore_real_stderr() {
        let saved = SAVED_STDERR.swap(-1, Ordering::SeqCst);
        if saved >= 0 {
            unsafe {
                libc::dup2(saved, libc::STDERR_FILENO);
                libc::close(saved);
            }
        }
    }

    /// The real terminal's stderr, for a child this process hands the terminal
    /// to.
    ///
    /// The capture is for diagnostics the *runtime* writes behind the drawn
    /// screen. A child the person is looking at — `$EDITOR`, say — owns the
    /// terminal for its lifetime, and its own error output belongs on that
    /// terminal, not in a log the person is not reading. Returns `None` when no
    /// capture is installed, where inheriting is already correct.
    ///
    /// Duplicated rather than handed over: the panic hook still needs the saved
    /// descriptor after the child exits.
    pub fn stderr_for_terminal_handoff() -> Option<std::process::Stdio> {
        use std::os::fd::FromRawFd;

        let saved = SAVED_STDERR.load(Ordering::SeqCst);
        if saved < 0 {
            return None;
        }
        let duplicate = unsafe { libc::dup(saved) };
        (duplicate >= 0).then(|| unsafe { std::process::Stdio::from_raw_fd(duplicate) })
    }

    /// Where forwarded lines go.
    ///
    /// The log is the point, but it is not what makes the capture worth
    /// installing: taking the descriptor is. A session that cannot open its log
    /// and therefore declines to take fd 2 would bring the whole defect back
    /// with nothing saying so, so an unopenable log degrades to memory and the
    /// descriptor is taken either way.
    enum Sink {
        Log(File),
        /// Retained in this process only, and lost when the session ends. The
        /// person is told, because a diagnostic that is silently not being
        /// recorded is worse than one that is loudly not being recorded.
        Memory(Arc<Mutex<Vec<String>>>),
    }

    /// An installed capture. Dropping it restores fd 2 and drains whatever the
    /// runtime wrote before the pipe closed.
    pub struct RuntimeStderrCapture {
        /// Our own handle on the pipe's write end. fd 2 is a *dup* of it.
        write_end: RawFd,
        reader: Option<JoinHandle<()>>,
        log_path: Option<PathBuf>,
        retained: Option<Arc<Mutex<Vec<String>>>>,
        degraded: Option<String>,
        torn_down: bool,
    }

    impl RuntimeStderrCapture {
        /// Install the capture on fd 2 and start forwarding to the default
        /// diagnostics log.
        pub fn install() -> std::io::Result<Self> {
            match super::diagnostics_log_path() {
                Some(path) => Self::install_to(&path),
                None => Self::install_with(
                    None,
                    Some("there is no Burin home to write it into".to_string()),
                ),
            }
        }

        /// Install the capture, forwarding to an explicit log path.
        ///
        /// The panic hook is installed *after* `ratatui::init` so that it runs
        /// *before* ratatui's: hooks chain most-recent-first, and the panic
        /// message has to reach a real fd 2, not the pipe. Restoring the
        /// descriptor before the terminal is restored is the whole point —
        /// otherwise a crash while the TUI owns the screen loses its own
        /// message.
        pub fn install_to(log_path: &Path) -> std::io::Result<Self> {
            let opened = log_path
                .parent()
                .map_or(Ok(()), std::fs::create_dir_all)
                .and_then(|()| OpenOptions::new().create(true).append(true).open(log_path));
            match opened {
                Ok(file) => Self::install_with(Some((log_path.to_path_buf(), file)), None),
                // Not an error: the descriptor still has to be taken. The
                // reason is carried so the surface can say it.
                Err(error) => Self::install_with(
                    None,
                    Some(format!(
                        "{} could not be opened: {error}",
                        log_path.display()
                    )),
                ),
            }
        }

        fn install_with(
            log: Option<(PathBuf, File)>,
            degraded: Option<String>,
        ) -> std::io::Result<Self> {
            let (log_path, sink, retained) = match log {
                Some((path, file)) => (Some(path), Sink::Log(file), None),
                None => {
                    let retained = Arc::new(Mutex::new(Vec::new()));
                    (None, Sink::Memory(Arc::clone(&retained)), Some(retained))
                }
            };

            let mut fds: [libc::c_int; 2] = [0; 2];
            if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
                return Err(std::io::Error::last_os_error());
            }
            let (read_end, write_end) = (fds[0], fds[1]);

            let saved = unsafe { libc::dup(libc::STDERR_FILENO) };
            if saved < 0 {
                let error = std::io::Error::last_os_error();
                unsafe {
                    libc::close(read_end);
                    libc::close(write_end);
                }
                return Err(error);
            }
            if unsafe { libc::dup2(write_end, libc::STDERR_FILENO) } < 0 {
                let error = std::io::Error::last_os_error();
                unsafe {
                    libc::close(read_end);
                    libc::close(write_end);
                    libc::close(saved);
                }
                return Err(error);
            }
            SAVED_STDERR.store(saved, Ordering::SeqCst);

            let previous_hook = panic::take_hook();
            panic::set_hook(Box::new(move |info| {
                restore_real_stderr();
                previous_hook(info);
            }));

            let reader = std::thread::Builder::new()
                .name("burin-tui-runtime-stderr".to_string())
                .spawn(move || forward(read_end, sink))?;

            Ok(Self {
                write_end,
                reader: Some(reader),
                log_path,
                retained,
                degraded,
                torn_down: false,
            })
        }

        /// Where forwarded lines are being written, or `None` when they are
        /// only being retained in memory.
        pub fn log_path(&self) -> Option<&Path> {
            self.log_path.as_deref()
        }

        /// Why the log is not being written, in words a person can act on.
        ///
        /// `None` means the log is being written. A caller that ignores this
        /// ships a session whose diagnostics silently go nowhere, which is the
        /// same shape as the defect this capture exists to fix.
        pub fn degraded_reason(&self) -> Option<&str> {
            self.degraded.as_deref()
        }

        /// Tear the capture down and return the lines held in memory.
        ///
        /// A line with no trailing newline only reaches the sink when the pipe
        /// reaches EOF, which is teardown. So there is no point at which a
        /// live capture can be asked what it is holding without racing its own
        /// reader; the honest read is this one, after the join.
        pub fn finish(mut self) -> Vec<String> {
            let retained = self.retained.clone();
            self.teardown();
            retained
                .and_then(|retained| retained.lock().ok().map(|lines| lines.clone()))
                .unwrap_or_default()
        }

        /// Restore fd 2, close our copy of the pipe, and join the reader.
        ///
        /// Order matters. fd 2 has to stop pointing at the pipe before the
        /// write end is closed, or a write racing the teardown would hit a
        /// closed descriptor; and the end line has to follow everything this
        /// process wrote. Idempotent so `finish` and `Drop` cannot close the
        /// same descriptor twice, which on a busy process would close whatever
        /// reused the number.
        fn teardown(&mut self) {
            if self.torn_down {
                return;
            }
            self.torn_down = true;
            restore_real_stderr();
            // Starts with a newline to end a line the runtime left open.
            let end = [b"\n", END_OF_CAPTURE, b"\n"].concat();
            unsafe {
                libc::write(self.write_end, end.as_ptr().cast(), end.len());
                libc::close(self.write_end);
            }
            if let Some(reader) = self.reader.take() {
                let _ = reader.join();
            }
        }
    }

    /// Read whole lines off the pipe and tag each one into the log.
    ///
    /// Line-oriented on purpose: a partial write is held until its newline so a
    /// tag can never land mid-sentence. The final flush covers a runtime that
    /// wrote without a trailing newline, which is exactly what the warning
    /// behind `#8980` did.
    fn forward(read_end: RawFd, mut sink: Sink) {
        let reader = BufReader::new(unsafe { File::from_raw_fd(read_end) });
        for line in reader.split(b'\n') {
            let Ok(line) = line else { break };
            if line == END_OF_CAPTURE {
                break;
            }
            if line.is_empty() {
                continue;
            }
            let text = String::from_utf8_lossy(&line);
            match &mut sink {
                Sink::Log(file) => {
                    let _ = append_tagged_line(file, SOURCE_TAG, &text);
                }
                Sink::Memory(retained) => {
                    if let Ok(mut retained) = retained.lock() {
                        // Bounded: a runtime in a diagnostic loop must not be
                        // able to grow this until the session runs out of
                        // memory. The oldest line goes first.
                        if retained.len() >= RETAINED_LINE_CAP {
                            retained.remove(0);
                        }
                        retained.push(format!("[{SOURCE_TAG}] {}", text.trim_end_matches('\r')));
                    }
                }
            }
        }
        if let Sink::Log(file) = &mut sink {
            let _ = file.flush();
        }
    }

    /// How many lines the in-memory fallback holds before dropping the oldest.
    const RETAINED_LINE_CAP: usize = 256;

    impl Drop for RuntimeStderrCapture {
        fn drop(&mut self) {
            self.teardown();
        }
    }
}

#[cfg(not(unix))]
mod imp {
    use std::path::{Path, PathBuf};

    pub const SOURCE_TAG: &str = "runtime stderr";

    /// No-op: descriptor capture is POSIX-shaped. On Windows the console host
    /// does not share this failure, and the typed notice path (`#9118`) carries
    /// the product behavior on every platform.
    pub struct RuntimeStderrCapture;

    impl RuntimeStderrCapture {
        pub fn install() -> std::io::Result<Self> {
            Ok(Self)
        }

        pub fn install_to(_log_path: &Path) -> std::io::Result<Self> {
            Ok(Self)
        }

        pub fn log_path(&self) -> Option<&Path> {
            None
        }

        pub fn degraded_reason(&self) -> Option<&str> {
            None
        }

        pub fn finish(self) -> Vec<String> {
            Vec::new()
        }
    }

    pub fn restore_real_stderr() {}

    pub fn stderr_for_terminal_handoff() -> Option<std::process::Stdio> {
        None
    }
}

/// What the person is told when runtime diagnostics are not reaching disk.
///
/// Product words: "notes from the agent runtime", not "stderr", and the
/// consequence ("kept only until this session ends") before the cause. Lives
/// here rather than at the call site so the surface test and the startup path
/// assert the same sentence.
pub fn degraded_notice(reason: &str) -> String {
    burin_tui_util::localized_format!("Notes from the agent runtime are being kept only until this session ends, because {reason}. Nothing else changes.", reason = reason)
}

pub use imp::{restore_real_stderr, stderr_for_terminal_handoff, RuntimeStderrCapture, SOURCE_TAG};

#[cfg(test)]
mod tests {
    use super::{append_title_failure_to, TitleGenerationFailure};

    #[test]
    fn title_failure_appends_directly_without_stderr_capture() {
        let root = tempfile::tempdir().expect("temporary Burin home");
        let path = root.path().join("runtime-notes.log");

        append_title_failure_to(&path, &TitleGenerationFailure::NoModelRoute)
            .expect("direct note append");

        let notes = std::fs::read_to_string(path).expect("runtime notes");
        assert_eq!(
            notes,
            "[session title] No model route was available for the session title.\n"
        );
    }
}
