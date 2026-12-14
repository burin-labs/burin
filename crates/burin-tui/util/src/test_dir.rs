//! One owner for "this test needs a scratch directory".
//!
//! Test helpers across this workspace returned `TempDir::keep()` as a bare
//! `PathBuf`, so no test ever removed its directory. Every CI job left one per
//! test in the runner's TMPDIR, many holding Git repositories, and the hourly
//! runner cleanup spent its whole deadline deleting them.
//!
//! [`TestDir`] removes its directory when dropped and dereferences to [`Path`],
//! so a helper can return it where it used to return the kept `PathBuf`.

use std::ffi::OsStr;
use std::ops::Deref;
use std::path::Path;

/// A test-owned temp directory that is removed when it goes out of scope.
#[derive(Debug)]
pub struct TestDir(tempfile::TempDir);

impl TestDir {
    /// A fresh directory named `<prefix><random>` under the process temp dir.
    pub fn new(prefix: &str) -> Self {
        Self(
            tempfile::Builder::new()
                .prefix(prefix)
                .tempdir()
                .expect("create test temp dir"),
        )
    }

    /// A fresh directory named `<prefix><random>` under `parent`.
    pub fn new_in(prefix: &str, parent: impl AsRef<Path>) -> Self {
        Self(
            tempfile::Builder::new()
                .prefix(prefix)
                .tempdir_in(parent)
                .expect("create test temp dir"),
        )
    }
}

impl Deref for TestDir {
    type Target = Path;

    fn deref(&self) -> &Path {
        self.0.path()
    }
}

impl AsRef<Path> for TestDir {
    fn as_ref(&self) -> &Path {
        self.0.path()
    }
}

impl AsRef<OsStr> for TestDir {
    fn as_ref(&self) -> &OsStr {
        self.0.path().as_os_str()
    }
}
