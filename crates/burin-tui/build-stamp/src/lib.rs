//! The git source identity stamped into the `burin` executable.
//!
//! Only the binary depends on this crate; it hands the values to
//! `burin_tui_util::product_info::install_source_stamp` at startup. See
//! `Cargo.toml` for why the stamp is kept out of the shared crates.

/// Full commit the build ran at, or `nogit` outside a repository.
pub const GIT_SHA: &str = env!("BURIN_GIT_SHA");

/// Whether a compiled input differed from [`GIT_SHA`] when the build ran.
pub const GIT_DIRTY: bool = matches!(env!("BURIN_GIT_DIRTY").as_bytes(), b"1");

/// Commit time of [`GIT_SHA`] in Unix seconds, or `unknown`.
pub const GIT_COMMIT_UNIX: &str = env!("BURIN_GIT_COMMIT_UNIX");
