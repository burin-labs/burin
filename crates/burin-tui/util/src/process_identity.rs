//! Whether this process is Burin itself or a test program that links its code.
//!
//! A test must never find a real key of the person running it, whatever it
//! asserts: a failure message would print it. Every place that looks for saved
//! keys asks here.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

/// cargo-nextest exports this into every test process it runs.
const NEXTEST_ENV: &str = "NEXTEST";
/// Set for a debug build of Burin that a test starts.
pub const TEST_KEYS_ONLY_ENV: &str = "BURIN_TEST_KEYS_ONLY";

/// Set by the terminal app's `main` and by the Mac app, and by nothing else.
static IS_BURIN: AtomicBool = AtomicBool::new(false);

/// Record that this process is Burin itself, so it may look for saved keys.
///
/// The first line of the `burin` binary's `main`; the Mac app answers through
/// the shared library's `HostSessionInputs`. A test binary links the same
/// crates but never runs that `main`, so it stays without access however Cargo
/// names or places it, and an installed Burin always has it wherever it lives.
pub fn declare_burin_process() {
    IS_BURIN.store(true, Ordering::Release);
}

/// Whether this process must stay away from saved credentials.
///
/// Anything that has not declared itself counts as a test. cargo-nextest's
/// variable also reaches a Burin that a test starts, so a debug build heeds it;
/// a release build never does, because a user's shell may carry it.
pub fn in_test_process() -> bool {
    test_process_for(
        IS_BURIN.load(Ordering::Acquire),
        cfg!(debug_assertions),
        std::env::var_os(NEXTEST_ENV).is_some(),
    )
}

fn test_process_for(declared: bool, debug_build: bool, nextest: bool) -> bool {
    !declared || (debug_build && nextest)
}

/// Whether this process may read keys from the file `path`.
///
/// Burin may read any. A test, and a Burin it starts, may read only a file that
/// lies in a temporary folder once links are followed: the made-up keys a
/// test writes are there, and a person's own are not.
pub fn may_read_key_file(path: &Path) -> bool {
    let test_keys_only = in_test_process()
        || (cfg!(debug_assertions) && std::env::var_os(TEST_KEYS_ONLY_ENV).is_some());
    !test_keys_only || is_in_temporary_folder(path)
}

fn is_in_temporary_folder(path: &Path) -> bool {
    let Ok(file) = path.canonicalize() else {
        return false;
    };
    // Tests that need short paths write in `/tmp`. macOS keeps each account's
    // temporary folder in `/var/folders`, which a program with its own `TMPDIR`
    // does not see as one.
    let fixed: &[&str] = match std::env::consts::OS {
        "macos" => &["/tmp", "/var/folders"],
        "windows" => &[],
        _ => &["/tmp"],
    };
    fixed
        .iter()
        .map(PathBuf::from)
        .chain([std::env::temp_dir()])
        .filter_map(|folder| folder.canonicalize().ok())
        .any(|folder| file.starts_with(folder))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_declared_burin_process_may_open_saved_credentials() {
        // A test binary, in either profile and under either runner.
        assert!(test_process_for(false, true, false));
        assert!(test_process_for(false, false, false));
        assert!(test_process_for(false, true, true));
        // A debug Burin that a nextest test started.
        assert!(test_process_for(true, true, true));
        // `cargo run`, and an installed Burin even where the variable is set.
        assert!(!test_process_for(true, true, false));
        assert!(!test_process_for(true, false, false));
        assert!(!test_process_for(true, false, true));
    }

    #[test]
    fn a_link_in_the_temporary_folder_does_not_reach_a_file_outside_it() {
        let folder = tempfile::tempdir().unwrap();
        let inside = folder.path().join("made-up.env");
        std::fs::write(&inside, "").unwrap();
        assert!(may_read_key_file(&inside));

        let outside = Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml");
        assert!(outside.is_file());
        assert!(!may_read_key_file(&outside));
        #[cfg(unix)]
        {
            let link = folder.path().join("link.env");
            std::os::unix::fs::symlink(&outside, &link).unwrap();
            assert!(!may_read_key_file(&link));
        }
    }
}
