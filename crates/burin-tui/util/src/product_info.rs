//! Shared Burin product version and build identity for Rust surfaces.

use std::{
    sync::OnceLock,
    time::{SystemTime, UNIX_EPOCH},
};

const VERSION_RAW: &str = include_str!("../../../../VERSION");

/// The git commit an executable was built from. Stamped by
/// `burin-tui-build-stamp`, which only the binary links, and installed by its
/// `main` through [`install_source_stamp`]. Compiling it into this crate made
/// every commit recompile everything that depends on `util`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SourceStamp {
    /// Full commit, `nogit` outside a repository.
    pub sha: &'static str,
    /// Whether a compiled input differed from `sha` at build time.
    pub dirty: bool,
    /// Commit time in Unix seconds, or `unknown`.
    pub commit_unix: &'static str,
}

static SOURCE_STAMP: OnceLock<SourceStamp> = OnceLock::new();

/// Record the executable's source stamp. Call first in `main`. Without it the
/// commit reads `unknown`, which every provenance check refuses, so a binary
/// that forgets fails closed rather than claiming a commit. A second install
/// is ignored.
pub fn install_source_stamp(stamp: SourceStamp) {
    let _ = SOURCE_STAMP.set(stamp);
}

fn source_stamp() -> SourceStamp {
    SOURCE_STAMP.get().copied().unwrap_or(SourceStamp {
        sha: "unknown",
        dirty: false,
        commit_unix: "unknown",
    })
}

const HARN_VERSION: &str = match option_env!("BURIN_HARN_VERSION") {
    Some(version) => version,
    None => "unknown",
};

const HARN_REVISION: &str = match option_env!("BURIN_HARN_REVISION") {
    Some(revision) => revision,
    None => "unknown",
};

const HARN_SOURCE_KIND: &str = match option_env!("BURIN_HARN_SOURCE_KIND") {
    Some(kind) => kind,
    None => "release_pin",
};

const HARN_SOURCE_PATH: &str = match option_env!("BURIN_HARN_SOURCE_PATH") {
    Some(path) => path,
    None => "",
};

const BUILD_PROFILE: &str = match option_env!("BURIN_BUILD_PROFILE") {
    Some(profile) => profile,
    None => "unknown",
};

const BUILD_OPT_LEVEL: &str = match option_env!("BURIN_BUILD_OPT_LEVEL") {
    Some(level) => level,
    None => "",
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LinkedHarnBuild {
    pub version: &'static str,
    pub revision: &'static str,
    /// `"release_pin"` when the version is a released tag, `"source_linked"`
    /// when this build was linked against a local Harn checkout.
    pub source_kind: &'static str,
    /// The linked Harn checkout, when `source_kind` is `"source_linked"`.
    /// Empty otherwise.
    pub source_path: &'static str,
}

impl LinkedHarnBuild {
    /// Whether this build's Harn came from a local checkout rather than a
    /// release. Callers that record run provenance must say which, because a
    /// source-linked run cannot be reproduced from a version string alone.
    pub fn is_source_linked(&self) -> bool {
        self.source_kind == "source_linked"
    }
}

pub fn version() -> &'static str {
    VERSION_RAW.trim()
}

/// The Cargo profile this executable was compiled under: `release`, `debug`
/// (Cargo's name for the dev profile), a custom profile's name, or `unknown`
/// when the build script did not stamp it.
pub fn build_profile() -> &'static str {
    BUILD_PROFILE
}

/// The opt-level this crate was compiled at, as Cargo reported it to the build
/// script; empty when unstamped.
pub fn build_opt_level() -> &'static str {
    BUILD_OPT_LEVEL
}

/// Whether the linked runtime was compiled with optimization. Decided from the
/// opt-level rather than the profile name, so a custom optimized profile
/// counts and a renamed one cannot lie. The dev profile pins the Harn crates
/// at opt-level 0, so a timing read from an unoptimized executable measures
/// the profile, not the loop.
pub fn is_optimized_build() -> bool {
    !BUILD_OPT_LEVEL.is_empty() && BUILD_OPT_LEVEL != "0"
}

pub fn git_sha() -> &'static str {
    source_stamp().sha
}

pub fn is_dirty() -> bool {
    source_stamp().dirty
}

pub fn linked_harn() -> LinkedHarnBuild {
    LinkedHarnBuild {
        version: HARN_VERSION,
        revision: HARN_REVISION,
        source_kind: HARN_SOURCE_KIND,
        source_path: HARN_SOURCE_PATH,
    }
}

pub fn build_identity() -> &'static str {
    static IDENTITY: OnceLock<String> = OnceLock::new();
    IDENTITY.get_or_init(|| format_build_identity(source_stamp(), SystemTime::now()))
}

fn format_build_identity(stamp: SourceStamp, now: SystemTime) -> String {
    let dirty = if stamp.dirty { "-dirty" } else { "" };
    // Keep the artifact/provenance API exact while retaining the compact
    // identity users expect in the TUI and `--version` output.
    let display_sha = stamp.sha.get(..7).unwrap_or(stamp.sha);
    let identity = format!("v{} {}{}", version(), display_sha, dirty);
    let age = stamp
        .commit_unix
        .parse::<u64>()
        .ok()
        .zip(now.duration_since(UNIX_EPOCH).ok())
        .and_then(|(commit, now)| source_age_days_at(commit, now.as_secs()))
        .and_then(source_age_label_for_days);
    match age {
        Some(age) => format!("{identity}, {age}"),
        None => identity,
    }
}

/// Human-readable age of the source commit linked into this executable.
///
/// This is deliberately source age rather than build age: rebuilding an old
/// checkout today must not make an old binary look fresh.
pub fn source_age_label(now: SystemTime) -> Option<String> {
    source_age_days(now).and_then(source_age_label_for_days)
}

/// Unix timestamp of the source commit linked into this executable.
pub fn source_commit_unix() -> Option<u64> {
    source_stamp().commit_unix.parse::<u64>().ok()
}

/// Whole days elapsed since the linked source commit at `now`.
pub fn source_age_days(now: SystemTime) -> Option<u64> {
    let commit_seconds = source_commit_unix()?;
    let now_seconds = now.duration_since(UNIX_EPOCH).ok()?.as_secs();
    source_age_days_at(commit_seconds, now_seconds)
}

fn source_age_days_at(commit_seconds: u64, now_seconds: u64) -> Option<u64> {
    let elapsed = now_seconds.checked_sub(commit_seconds)?;
    Some(elapsed / 86_400)
}

fn source_age_label_for_days(days: u64) -> Option<String> {
    if days == 0 {
        None
    } else if days == 1 {
        Some("source 1 day old".to_string())
    } else {
        Some(format!("source {days} days old"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_is_trimmed_semver() {
        assert_eq!(version(), version().trim());
        let parts = version().split('.').collect::<Vec<_>>();
        assert_eq!(parts.len(), 3, "{parts:?}");
        assert!(parts.iter().all(|part| !part.is_empty()));
    }

    #[test]
    fn build_identity_shows_short_sha_dirty_marker_and_source_age() {
        let stamp = SourceStamp {
            sha: "0123456789abcdef0123456789abcdef01234567",
            dirty: true,
            commit_unix: "1000000",
        };
        let now = UNIX_EPOCH + std::time::Duration::from_secs(1_000_000 + 3 * 86_400);
        assert_eq!(
            format_build_identity(stamp, now),
            format!("v{} 0123456-dirty, source 3 days old", version())
        );
        let clean = SourceStamp {
            dirty: false,
            ..stamp
        };
        assert_eq!(
            format_build_identity(
                clean,
                UNIX_EPOCH + std::time::Duration::from_secs(1_000_000)
            ),
            format!("v{} 0123456", version())
        );
    }

    #[test]
    fn source_age_uses_commit_time_not_build_time() {
        assert_eq!(source_age_days_at(1_000_000, 1_000_001), Some(0));
        assert_eq!(source_age_days_at(1_000_000, 1_086_400), Some(1));
        assert_eq!(source_age_days_at(1_000_000, 1_259_200), Some(3));
        assert_eq!(source_age_days_at(1_000_001, 1_000_000), None);
        assert_eq!(source_age_label_for_days(0), None);
        assert_eq!(
            source_age_label_for_days(1).as_deref(),
            Some("source 1 day old")
        );
        assert_eq!(
            source_age_label_for_days(3).as_deref(),
            Some("source 3 days old")
        );
    }

    #[test]
    fn linked_harn_build_has_release_and_immutable_identity() {
        let harn = linked_harn();
        if harn.is_source_linked() {
            // A source-linked build records the version its linked checkout
            // declares (a Cargo version, no `v` prefix) and the commit it was
            // built from. The release-label assertion below does not apply.
            assert!(!harn.version.is_empty(), "{}", harn.version);
            assert!(
                !harn.source_path.is_empty(),
                "source-linked build names no root"
            );
        } else {
            release_pin_label_is_well_formed(harn.version).unwrap_or_else(|why| {
                panic!("{why}: {}", harn.version);
            });
            assert_eq!(harn.source_path, "");
        }
        assert_eq!(harn.revision.len(), 40, "{}", harn.revision);
        assert!(harn.revision.bytes().all(|byte| {
            byte.is_ascii_digit() || (byte.is_ascii_lowercase() && byte.is_ascii_hexdigit())
        }));
    }

    /// A RELEASE PIN HAS TWO LABEL SHAPES, and the assertion above used to
    /// accept only one. `.harn-version` alone records the tag, `v0.10.140`. A
    /// `.harn-revision` pin records the version the pinned commit's crates
    /// declare instead, because the tag names the last release and the
    /// `harn-vm` compiled in is not it; that label is a Cargo version with no
    /// `v` and usually a `-dev` pre-release. Requiring the prefix refused
    /// every commit-pinned repin, which is a first-class path.
    ///
    /// The two shapes do not overlap, and that is the invariant worth holding:
    /// a tag label names a release, so it carries no pre-release.
    fn release_pin_label_is_well_formed(version: &str) -> Result<(), String> {
        let tagged = version.starts_with('v');
        let bare = version.strip_prefix('v').unwrap_or(version);
        let (numbers, prerelease) = match bare.split_once('-') {
            Some((numbers, prerelease)) => (numbers, Some(prerelease)),
            None => (bare, None),
        };
        let parts: Vec<&str> = numbers.split('.').collect();
        if parts.len() != 3
            || parts
                .iter()
                .any(|part| part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()))
        {
            return Err("a pin label is three numeric parts".to_string());
        }
        if prerelease.is_some_and(|prerelease| prerelease.is_empty()) {
            return Err("a pre-release suffix names something".to_string());
        }
        if tagged && prerelease.is_some() {
            return Err("a tag label names a release, so it carries no pre-release".to_string());
        }
        Ok(())
    }

    #[test]
    fn a_release_pin_label_is_a_tag_or_a_resolved_cargo_version() {
        // Both shapes the build script can stamp, each exercised here so the
        // assertion above is not left proving only whichever one this tree
        // happens to be pinned to.
        assert!(release_pin_label_is_well_formed("v0.10.140").is_ok());
        assert!(release_pin_label_is_well_formed("0.10.141-dev").is_ok());
        assert!(release_pin_label_is_well_formed("0.10.141").is_ok());

        // A tag label naming a pre-release means the build recorded the last
        // release for a commit that is not it, which is the mistake the build
        // script's own comment records.
        assert!(release_pin_label_is_well_formed("v0.10.141-dev").is_err());
        assert!(release_pin_label_is_well_formed("0.10.141-").is_err());
        assert!(release_pin_label_is_well_formed("0.10").is_err());
        assert!(release_pin_label_is_well_formed("unknown").is_err());
        assert!(release_pin_label_is_well_formed("0.10.x").is_err());
    }
}
