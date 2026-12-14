//! Capture the git commit the `burin` executable was built from, and whether
//! any compiled input differs from it.

// `util`'s build script shares this module for its Harn source checks.
#[allow(dead_code)]
mod git_build_stamp;

use std::env;
use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("manifest directory"));
    let repo_root = manifest_dir
        .parent()
        .and_then(|path| path.parent())
        .and_then(|path| path.parent())
        .expect("repository root");

    // This value is an artifact admission identity, not presentation text.
    // Abbreviated object names are repository-relative and can become
    // ambiguous as history grows; carry the immutable commit in full and let
    // presentation layers shorten it when space is constrained.
    let git = git_build_stamp::capture(repo_root);

    println!("cargo:rustc-env=BURIN_GIT_SHA={}", git.sha);
    println!("cargo:rustc-env=BURIN_GIT_DIRTY={}", git.dirty);
    println!("cargo:rustc-env=BURIN_GIT_COMMIT_UNIX={}", git.commit_unix);

    git_build_stamp::emit_repository_watches(repo_root, &git.scope);
    git_build_stamp::emit_watch_path(&manifest_dir.join("build.rs"));
    git_build_stamp::emit_watch_path(&manifest_dir.join("git_build_stamp.rs"));
}
