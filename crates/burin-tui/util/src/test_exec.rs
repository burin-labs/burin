//! ONE owner for "this test needs a program it can spawn".
//!
//! # The defect this exists to make impossible
//!
//! Twenty-odd tests across this workspace each wrote a `#!/bin/sh` stub into a
//! temp directory, chmod'd it executable, and then spawned it. On Linux that
//! shape fails intermittently with `ETXTBSY` — "Text file busy" (`os error
//! 26`) — and it took two tracked flakes to
//! establish what actually causes it.
//!
//! It is **not** a leaked file handle, and it is not fixed by closing, syncing,
//! or atomically renaming the file before the spawn. `fs::write` already closes
//! its handle before it returns.
//!
//! `execve` refuses a file whose inode has a raised writer count
//! (`i_writecount`), and that count belongs to the open file *description*, not
//! to a descriptor. A test binary runs its tests on parallel threads, so while
//! thread A holds the stub open for writing, thread B may `fork` — for its own
//! unrelated `Command::spawn` — and the child inherits a duplicate of A's write
//! descriptor. `O_CLOEXEC` does not save it: the kernel checks the writer count
//! in `open_exec`, *before* it closes the child's close-on-exec descriptors. So
//! when A closes its own handle, the inode still has a writer — the forked
//! child — and A's `execve` of the stub returns `ETXTBSY`. This is
//! rust-lang/rust#39237.
//!
//! The window is the write itself, so every "close it harder" fix leaves the
//! race exactly as wide. Staging to a temp file and renaming does not help
//! either: `rename` does not change the inode, so the descriptor the forked
//! child inherited still points at the file that ends up being exec'd, and the
//! `fsync` in a durable replace makes the window *longer*.
//!
//! # The property that does remove it
//!
//! **The exec target must be an inode no test process ever opened for
//! writing.** Nothing else is sufficient, and nothing weaker than that can be
//! asserted deterministically.
//!
//! So [`publish_shell_stub`] never writes the file it hands back. It writes the
//! stub's *behavior* into a plain data file — only ever read, and reading never
//! raises a writer count — and publishes the spawnable path as a **symlink** to
//! the checked-in [shim](../test-fixtures/shell-stub-shim.sh), an inode that
//! lives in git and that no test writes. Creating a symlink does not open its
//! target for writing, so there is no window at all.
//!
//! That property is structural, which means a test can assert it without
//! reproducing a race: see `published_stub_is_never_written_by_this_process`.
//!
//! # Why this is shared rather than per-crate
//!
//! The same three lines were pasted into `app`, `headless`, `host`, and `util`.
//! A per-crate copy cannot hold the invariant, because the invariant is about
//! which inode gets exec'd, and every copy that writes its own target reopens
//! the race for the whole binary it links into. `scripts/check-exec-stubs.ts`
//! keeps it that way: a Rust source that marks a file executable itself fails
//! the build.

use std::path::{Path, PathBuf};

/// The checked-in program every published stub actually execs.
///
/// Resolved from *this* crate's manifest directory, so a consumer in any crate
/// gets the same shim without knowing where it lives.
const SHIM: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/test-fixtures/shell-stub-shim.sh"
);

/// The one program every published stub execs. Exposed so a test can assert
/// what its stub resolves to.
pub fn shim_path() -> PathBuf {
    PathBuf::from(SHIM)
}

/// Where the shim looks for the behavior of a stub published at `path`.
///
/// Hidden and suffixed so it does not collide with a test that asserts on the
/// visible contents of its temp directory.
pub fn stub_body_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .expect("a stub path names a file")
        .to_str()
        .expect("a stub path is utf-8");
    path.with_file_name(format!(".{name}.stub-body"))
}

/// Publish a spawnable `/bin/sh` stub at `path` that runs `body`.
///
/// `body` is shell source, without a `#!` line — it is run by `/bin/sh` with
/// the stub's own arguments in `"$@"`, so `$1`, `$*`, and `exit` behave exactly
/// as they did when these stubs were hand-written scripts.
///
/// After this returns, `path` is immediately spawnable and can never yield
/// `ETXTBSY`, because `path` is a symlink to a checked-in file rather than
/// something this process wrote. See the module docs for why that is the only
/// fix that works.
///
/// Returns `path` for convenient chaining.
///
/// # Panics
///
/// Panics on any I/O failure, which is what a test wants: a stub that did not
/// get published is a broken test, not a condition to handle.
#[cfg(unix)]
pub fn publish_shell_stub(path: &Path, body: &str) -> PathBuf {
    use std::fs;

    let shim = shim_path();
    assert!(
        shim.is_file(),
        "the checked-in stub shim is missing at {}; test-fixtures/ must ship with the crate",
        shim.display()
    );

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).expect("create the stub's directory");
    }

    // Only ever READ by the shim. Writing it cannot raise the writer count of
    // anything that gets exec'd, so this write is outside the race entirely.
    fs::write(stub_body_path(path), body).expect("write the stub body");

    // Replace rather than fail, so a test may republish a stub mid-run to
    // change its behavior.
    match fs::symlink_metadata(path) {
        Ok(_) => fs::remove_file(path).expect("remove the previous stub"),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => panic!("stat the stub path: {error}"),
    }
    std::os::unix::fs::symlink(&shim, path).expect("publish the stub symlink");

    path.to_path_buf()
}

#[cfg(all(test, unix))]
mod tests {
    use std::fs;
    use std::process::Command;

    use super::*;

    /// The structural falsifier for those two flakes.
    ///
    /// `ETXTBSY` is a race, so a green spawn proves nothing — the flake fired
    /// once in 518 passes. What *can* be proven deterministically is the
    /// property that makes the race impossible: the inode this test hands to
    /// `execve` is not one any test process opened for writing.
    ///
    /// This fails if anyone "simplifies" `publish_shell_stub` back into writing
    /// its own exec target, which is exactly how the defect returns.
    #[test]
    fn published_stub_is_never_written_by_this_process() {
        let temp = tempfile::tempdir().expect("tempdir");
        let stub = publish_shell_stub(&temp.path().join("gh"), "exit 0\n");

        let link = fs::symlink_metadata(&stub).expect("stat the stub");
        assert!(
            link.file_type().is_symlink(),
            "the exec target must be a symlink, not a file this process wrote"
        );
        assert_eq!(
            fs::canonicalize(&stub).expect("resolve the stub"),
            fs::canonicalize(shim_path()).expect("resolve the shim"),
            "the exec target must resolve to the checked-in shim"
        );

        // The behavior lives in a file that is only ever read. A reader never
        // raises an inode's writer count, so it is outside the race.
        let body = stub_body_path(&stub);
        assert!(body.is_file(), "the stub body must exist beside the stub");
        assert!(
            !fs::canonicalize(&body)
                .expect("resolve the body")
                .ends_with("shell-stub-shim.sh"),
            "the written body and the exec target must be different inodes"
        );
    }

    #[test]
    fn published_stub_runs_its_body_with_the_callers_arguments() {
        let temp = tempfile::tempdir().expect("tempdir");
        let log = temp.path().join("argv.log");
        let stub = publish_shell_stub(
            &temp.path().join("harn"),
            &format!(
                "printf '%s\\n' \"$*\" >> '{}'\nif [ \"$1\" = 'boom' ]; then exit 7; fi\nprintf 'ok\\n'\n",
                log.display()
            ),
        );

        let output = Command::new(&stub)
            .args(["pr", "view", "3217"])
            .output()
            .expect("spawn the published stub");
        assert!(output.status.success(), "stub must run: {output:?}");
        assert_eq!(String::from_utf8_lossy(&output.stdout), "ok\n");

        let failing = Command::new(&stub)
            .arg("boom")
            .status()
            .expect("spawn the published stub again");
        assert_eq!(failing.code(), Some(7), "the body owns the exit status");

        let seen = fs::read_to_string(&log).expect("read the argv log");
        assert_eq!(seen, "pr view 3217\nboom\n");
    }

    /// Stubs derive sibling capture files from `$0`. A body that saw its own
    /// path instead of the invoked one would write captures where no test
    /// looks — passing silently while asserting nothing.
    #[test]
    fn the_body_sees_the_invoked_path_as_dollar_zero() {
        let temp = tempfile::tempdir().expect("tempdir");
        let stub = publish_shell_stub(
            &temp.path().join("fake-harn.sh"),
            "printf '%s\\n' \"$0\" > \"$0.args\"\n",
        );

        assert!(Command::new(&stub).status().expect("spawn").success());
        let capture = temp.path().join("fake-harn.sh.args");
        assert_eq!(
            fs::read_to_string(&capture).expect("read the $0-derived capture"),
            format!("{}\n", stub.display()),
        );
    }

    #[test]
    fn republishing_a_stub_replaces_its_behavior() {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("tool");
        publish_shell_stub(&path, "exit 3\n");
        publish_shell_stub(&path, "exit 4\n");

        let status = Command::new(&path).status().expect("spawn");
        assert_eq!(status.code(), Some(4));
    }

    #[test]
    fn a_stub_without_a_body_fails_loudly() {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("tool");
        publish_shell_stub(&path, "exit 0\n");
        fs::remove_file(stub_body_path(&path)).expect("remove the body");

        let output = Command::new(&path).output().expect("spawn");
        assert_eq!(output.status.code(), Some(127));
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("no body at"),
            "a missing body must name itself: {output:?}"
        );
    }
}
