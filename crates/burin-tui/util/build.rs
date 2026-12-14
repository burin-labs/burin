//! Capture the linked Harn identity and Cargo profile once in the shared util
//! crate so every Rust surface reports the same build.
//!
//! The Burin git commit is deliberately NOT stamped here. It changes on every
//! commit, and everything that depends on `util` recompiled with it. The
//! `burin-tui-build-stamp` crate owns it; `main` installs it at startup.

mod build_support;
mod localization_build;
// Shared with the `burin` source stamp; this script uses only its Git helpers.
#[allow(dead_code)]
#[path = "../build-stamp/git_build_stamp.rs"]
mod git_build_stamp;

use std::env;
use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("manifest directory"));
    localization_build::generate(&manifest_dir);
    let tui_root = manifest_dir.parent().expect("TUI workspace root");
    let repo_root = tui_root
        .parent()
        .and_then(|path| path.parent())
        .expect("repository root");
    let version_path = repo_root.join(".harn-version");
    let revision_path = repo_root.join(".harn-revision");
    let lock_path = tui_root.join("Cargo.lock");
    // `BURIN_HARN_SOURCE_ROOT` binds this build to a local Harn checkout
    // instead of a released tag. The identity then comes from that checkout —
    // the version it declares and the commit it sits on — because `.harn-version`
    // names the last *release*, which an unreleased candidate is by definition
    // not. Recording the release label here is what made the product refuse its
    // own build: the runtime reported `0.10.121-dev`, Burin reported the label
    // `v0.10.120`, and the provenance guard called the truth stale.
    let harn = match env::var_os("BURIN_HARN_SOURCE_ROOT").map(PathBuf::from) {
        Some(root) => {
            let root = if root.is_absolute() {
                root
            } else {
                tui_root.join(root)
            };
            let revision = git_build_stamp::exact_clean_revision(&root).unwrap_or_else(|error| {
                panic!("could not establish local Harn source provenance: {error}")
            });
            // Naming a checkout does not redirect the build to it. Prove the
            // `harn-vm` this build compiles is that checkout's commit, or
            // refuse: a partial redirect stamped as `source_linked` is a claim
            // the binary cannot support, and the runtime rejects it later on
            // the same evidence, far from the cause.
            let version = build_support::verify_source_link(&root, &revision, &lock_path)
                .unwrap_or_else(|error| panic!("refusing to stamp a source-linked build: {error}"));
            build_support::HarnBuildProvenance {
                version,
                revision,
                source: build_support::HarnSourceKind::SourceLinked {
                    root: root.display().to_string(),
                },
            }
        }
        None => {
            build_support::load_harn_build_provenance(&version_path, &revision_path, &lock_path)
                .unwrap_or_else(|error| {
                    panic!("could not establish linked Harn build provenance: {error}")
                })
        }
    };

    println!("cargo:rustc-env=BURIN_HARN_VERSION={}", harn.version);
    println!("cargo:rustc-env=BURIN_HARN_REVISION={}", harn.revision);
    println!(
        "cargo:rustc-env=BURIN_HARN_SOURCE_KIND={}",
        harn.source.as_str()
    );
    println!(
        "cargo:rustc-env=BURIN_HARN_SOURCE_PATH={}",
        harn.source.root()
    );
    println!("cargo:rerun-if-env-changed=BURIN_HARN_SOURCE_ROOT");
    // The Cargo profile this executable was compiled under. A run's timing is
    // meaningless without it: the dev profile leaves the linked Harn VM at
    // opt-level 0, and an eval measured on it reports loop overhead an
    // optimized build never pays. Cargo hands a build script the profile name
    // and nothing else does, so it is captured here rather than inferred from
    // `cfg!(debug_assertions)`, which a profile can set either way.
    let profile = cargo_profile_name();
    let opt_level = env::var("OPT_LEVEL").expect("cargo sets OPT_LEVEL for build scripts");
    println!("cargo:rustc-env=BURIN_BUILD_PROFILE={profile}");
    println!("cargo:rustc-env=BURIN_BUILD_OPT_LEVEL={opt_level}");

    for path in [
        repo_root.join("VERSION"),
        version_path,
        lock_path,
        manifest_dir.join("build.rs"),
        manifest_dir.join("build_support.rs"),
        tui_root.join("build-stamp").join("git_build_stamp.rs"),
    ] {
        git_build_stamp::emit_watch_path(&path);
    }
    // Adding an inactive source-revision pin also rewrites the watched lockfile.
    // Once active, watch the pin itself so deletion is observed directly.
    if revision_path.exists() {
        git_build_stamp::emit_watch_path(&revision_path);
    }
}

/// Cargo's profile name. `PROFILE` is only ever `debug` or `release`, so a custom
/// profile such as `eval` would stamp as `release`; the build directory name is
/// the one place Cargo records it (`<target>/<profile>/build/<pkg>-<hash>/out`).
fn cargo_profile_name() -> String {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("cargo sets OUT_DIR for build scripts"));
    let mut dirs = out_dir
        .ancestors()
        .skip(2)
        .filter_map(|dir| dir.file_name());
    match (dirs.next(), dirs.next().and_then(|name| name.to_str())) {
        (Some(build), Some(profile)) if build == "build" => profile.to_owned(),
        _ => env::var("PROFILE").expect("cargo sets PROFILE for build scripts"),
    }
}
