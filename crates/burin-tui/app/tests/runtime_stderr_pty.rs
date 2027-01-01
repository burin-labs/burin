//! The runtime-stderr capture, proven against a real terminal (`#8980`).
//!
//! The defect was reported as a provider warning replacing the composer's own
//! line for the whole turn. Two plausible readings were wrong. It is not a
//! bracketed paste: a write to fd 2 with the alternate screen, raw mode and
//! bracketed paste all enabled returns zero bytes on stdin. It is not the
//! dogfood driver typing a sampled row back: the captured row is 119 cells
//! inside a 118-cell box, and a pasted row would have gone through the
//! composer buffer and rendered clipped to 118. A row wider than its own
//! border was never rendered at all.
//!
//! So the claim under test is about the descriptor, not the cell grid: while
//! the capture is installed, nothing this process writes to fd 2 reaches the
//! terminal, and every line of it reaches the diagnostics log tagged with its
//! source.
//!
//! A `TestBackend` cannot prove that. An fd 2 write never touches a
//! `TestBackend`'s buffer, so a "the composer row is unchanged" assertion over
//! one passes whether or not the capture exists — it would be green for the
//! wrong reason. The assertions here are paired with a negative control that
//! removes the capture and shows the bytes arriving at the terminal, so a
//! capture that silently stopped working fails this file.
//!
//! Unix only: the behavior is not platform-specific but observing it needs a
//! POSIX pseudo-terminal, and the capture itself is descriptor-shaped.
#![cfg(unix)]

use std::os::fd::RawFd;
use std::time::Duration;

use burin_tui_app::runtime_stderr::{RuntimeStderrCapture, SOURCE_TAG};

/// The exact string the linked runtime wrote in the reported session. Kept
/// verbatim so the regression is the issue's own artifact, not a paraphrase.
/// What a child holding the terminal writes to its own stderr.
const HANDOFF: &str = "the editor could not open that file";

const WARNING: &str = "warning: tool_format override: ollama:devstral-small-2:24b requested json over recommended native (parity: unknown)";

/// A pseudo-terminal whose slave stands in for the terminal the TUI owns.
struct Pty {
    master: RawFd,
    slave: RawFd,
}

impl Pty {
    fn open() -> Self {
        unsafe {
            let master = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
            assert!(master >= 0, "posix_openpt failed");
            assert_eq!(libc::grantpt(master), 0, "grantpt failed");
            assert_eq!(libc::unlockpt(master), 0, "unlockpt failed");
            let name = libc::ptsname(master);
            assert!(!name.is_null(), "ptsname failed");
            let slave = libc::open(name, libc::O_RDWR | libc::O_NOCTTY);
            assert!(slave >= 0, "opening the pty slave failed");
            Self { master, slave }
        }
    }

    /// Point fd 2 at the terminal, as it is for a person running the binary.
    /// Returns the previous fd 2 so the test harness's own stderr survives.
    fn take_stderr(&self) -> RawFd {
        unsafe {
            let saved = libc::dup(libc::STDERR_FILENO);
            assert!(saved >= 0, "saving the harness stderr failed");
            assert!(
                libc::dup2(self.slave, libc::STDERR_FILENO) >= 0,
                "pointing fd 2 at the pty failed"
            );
            saved
        }
    }

    /// Everything the terminal has received so far, without blocking on a
    /// terminal that correctly received nothing.
    fn drain(&self) -> Vec<u8> {
        unsafe {
            let flags = libc::fcntl(self.master, libc::F_GETFL);
            libc::fcntl(self.master, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
        let mut seen = Vec::new();
        let mut buffer = [0u8; 4096];
        // A couple of passes: the write and our read are in the same process
        // but the pty still moves bytes through the kernel.
        for _ in 0..20 {
            let read = unsafe { libc::read(self.master, buffer.as_mut_ptr().cast(), buffer.len()) };
            if read > 0 {
                seen.extend_from_slice(&buffer[..read as usize]);
            } else {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        seen
    }
}

/// Write to file descriptor 2 the way the linked runtime does.
///
/// Not `eprint!`: libtest installs a thread-local output capture that
/// intercepts the `print!`/`eprint!` macros before they reach a descriptor, so
/// a macro-based write would never touch fd 2 and both assertions below would
/// be green for the wrong reason. Harn's stdio facade writes to the real
/// descriptor, and so does this.
fn write_runtime_stderr(text: &str) {
    let written = unsafe { libc::write(libc::STDERR_FILENO, text.as_ptr().cast(), text.len()) };
    assert_eq!(written, text.len() as isize, "short write to fd 2");
}

fn restore_stderr(saved: RawFd) {
    unsafe {
        libc::dup2(saved, libc::STDERR_FILENO);
        libc::close(saved);
    }
}

/// Both halves live in one `#[test]` because fd 2 is process-wide: a second
/// test running concurrently would capture or release this one's descriptor.
#[test]
fn runtime_stderr_reaches_the_diagnostics_log_and_never_the_terminal() {
    let home = tempfile::tempdir().expect("temp home");
    let log = home.path().join("runtime-notes.log");

    // --- The regression. With the capture installed, the warning the runtime
    // writes must not reach the terminal, and must reach the log tagged.
    let pty = Pty::open();
    let saved = pty.take_stderr();
    let captured = {
        let capture = RuntimeStderrCapture::install_to(&log).expect("install the capture");
        // The runtime's path: straight to fd 2, with no trailing newline,
        // exactly as the reported warning was written.
        write_runtime_stderr(WARNING);
        // A child this process hands the terminal to must keep the real one:
        // its errors are for the person looking at the screen, not for a log.
        let mut editor = std::process::Command::new("sh");
        editor.args(["-c", &format!("printf '%s' '{HANDOFF}' >&2")]);
        if let Some(stderr) = burin_tui_app::runtime_stderr::stderr_for_terminal_handoff() {
            editor.stderr(stderr);
        }
        assert!(
            editor.status().expect("run the stand-in editor").success(),
            "the stand-in editor did not run"
        );

        // Dropping the capture restores fd 2 and drains the pipe, which is the
        // same ordering the session teardown uses.
        drop(capture);
        pty.drain()
    };
    restore_stderr(saved);

    let logged = std::fs::read_to_string(&log).expect("read the diagnostics log");
    assert!(
        logged.contains(WARNING),
        "the warning never reached the diagnostics log; log was {logged:?}"
    );
    assert!(
        logged.contains(SOURCE_TAG),
        "the forwarded line does not name its source; log was {logged:?}"
    );
    assert!(
        !captured
            .windows(WARNING.len())
            .any(|w| w == WARNING.as_bytes()),
        "the warning reached the terminal while the capture was installed: {:?}",
        String::from_utf8_lossy(&captured)
    );

    assert!(
        captured
            .windows(HANDOFF.len())
            .any(|w| w == HANDOFF.as_bytes()),
        "a child handed the terminal lost its own error to the capture: {:?}",
        String::from_utf8_lossy(&captured)
    );
    assert!(
        !logged.contains(HANDOFF),
        "the editor's error was swallowed into the diagnostics log; log was {logged:?}"
    );

    // --- The negative control. Without the capture the same write reaches the
    // terminal, so the assertion above is not passing vacuously.
    let pty = Pty::open();
    let saved = pty.take_stderr();
    write_runtime_stderr(WARNING);
    let uncaptured = pty.drain();
    restore_stderr(saved);

    assert!(
        uncaptured
            .windows(WARNING.len())
            .any(|w| w == WARNING.as_bytes()),
        "the negative control did not reproduce the defect, so the regression \
         above proves nothing: terminal saw {:?}",
        String::from_utf8_lossy(&uncaptured)
    );

    // --- A capture that cannot open its log must still take the descriptor.
    // Declining would bring the whole defect back with nothing saying so.
    let degraded_home = tempfile::tempdir().expect("temp home");
    // A file where a directory would have to be, so creating the parent fails.
    let blocker = degraded_home.path().join("not-a-directory");
    std::fs::write(&blocker, b"x").expect("write the blocker");
    let unopenable = blocker.join("runtime-notes.log");

    let pty = Pty::open();
    let saved = pty.take_stderr();
    let capture = RuntimeStderrCapture::install_to(&unopenable)
        .expect("an unopenable log must still install the capture");
    write_runtime_stderr(WARNING);
    let reason = capture.degraded_reason().map(ToString::to_string);
    let log_path = capture.log_path().map(ToOwned::to_owned);
    // `finish` tears down and then reads, so the line the runtime wrote
    // without a trailing newline has reached the sink at EOF.
    let retained = capture.finish();
    let seen = pty.drain();
    restore_stderr(saved);

    assert!(
        reason.is_some(),
        "a degraded capture must carry a reason the surface can say"
    );
    assert!(
        log_path.is_none(),
        "a degraded capture must not claim a log it is not writing"
    );
    assert!(
        !seen.windows(WARNING.len()).any(|w| w == WARNING.as_bytes()),
        "the descriptor was not taken, so the defect is back: {:?}",
        String::from_utf8_lossy(&seen)
    );
    assert!(
        retained.iter().any(|line| line.contains(WARNING)),
        "a degraded capture dropped the notes instead of holding them:          {retained:?}"
    );
    assert!(
        retained.iter().any(|line| line.contains(SOURCE_TAG)),
        "a retained line does not name its source: {retained:?}"
    );

    // --- A process that outlives the session and inherited the captured
    // descriptor must not hold the quit open.
    let log = home.path().join("outlived.log");
    let capture = RuntimeStderrCapture::install_to(&log).expect("install the capture");
    let mut outliving = std::process::Command::new("sleep")
        .arg("20")
        .spawn()
        .expect("start a process that outlives the capture");
    write_runtime_stderr(WARNING);
    let closing = std::time::Instant::now();
    drop(capture);
    let closed_after = closing.elapsed();
    outliving.kill().expect("stop the outliving process");
    outliving.wait().expect("reap the outliving process");
    assert!(
        closed_after < Duration::from_secs(5),
        "teardown waited {closed_after:?} for a process that inherited stderr"
    );
    let logged = std::fs::read_to_string(&log).expect("read the diagnostics log");
    assert_eq!(
        logged,
        format!("[{SOURCE_TAG}] {WARNING}\n"),
        "teardown must forward what was written before it and nothing of its own"
    );
}

/// A crash while the TUI owns the screen has to reach a real terminal, so the
/// panic hook must restore fd 2 before ratatui restores the terminal and the
/// default hook prints. Proven by reading the bytes on the child's real fd 2
/// after a forced panic, not by reading the hook.
#[test]
fn a_panic_restores_the_real_stderr_before_the_message_is_printed() {
    const TRIGGER: &str = "BURIN_TEST_PANIC_UNDER_CAPTURE";
    const MESSAGE: &str = "the crash message a person must still see";

    if std::env::var(TRIGGER).is_ok() {
        let log = std::path::PathBuf::from(std::env::var("BURIN_TEST_CAPTURE_LOG").unwrap());
        let _capture = RuntimeStderrCapture::install_to(&log).expect("install the capture");
        panic!("{MESSAGE}");
    }

    let home = tempfile::tempdir().expect("temp home");
    let log = home.path().join("panic.log");
    let output = std::process::Command::new(std::env::current_exe().expect("test binary"))
        .arg("a_panic_restores_the_real_stderr_before_the_message_is_printed")
        .arg("--exact")
        .arg("--nocapture")
        .env(TRIGGER, "1")
        .env("BURIN_TEST_CAPTURE_LOG", &log)
        .output()
        .expect("run the panicking child");

    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains(MESSAGE),
        "the panic message did not reach the real fd 2, so a crash under the \
         capture would be silent; child stderr was {stderr:?}"
    );
    let logged = std::fs::read_to_string(&log).unwrap_or_default();
    assert!(
        !logged.contains(MESSAGE),
        "the panic message went to the diagnostics log instead of the \
         terminal; log was {logged:?}"
    );
}
