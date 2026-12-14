#[path = "../build_support.rs"]
mod build_support;

use std::fs;
use std::path::Path;

use build_support::load_harn_build_provenance;
use tempfile::tempdir;

const HARN_VERSION: &str = "v9.9.9";
const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";

fn write_fixture(root: &Path, revision: Option<&str>, source: &str) {
    fs::write(root.join(".harn-version"), format!("{HARN_VERSION}\n")).expect("write version");
    if let Some(revision) = revision {
        fs::write(root.join(".harn-revision"), format!("{revision}\n")).expect("write revision");
    }
    fs::write(
        root.join("Cargo.lock"),
        format!(
            "version = 4\n\n[[package]]\nname = \"harn-vm\"\nversion = \"9.9.9\"\nsource = \"{source}\"\n\n[[package]]\nname = \"harn-stdlib\"\nversion = \"9.9.9\"\nsource = \"{source}\"\n\n[[package]]\nname = \"serde\"\nversion = \"1.0.0\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n"
        ),
    )
    .expect("write lock");
}

fn provenance(root: &Path) -> Result<build_support::HarnBuildProvenance, String> {
    load_harn_build_provenance(
        &root.join(".harn-version"),
        &root.join(".harn-revision"),
        &root.join("Cargo.lock"),
    )
}

#[test]
fn release_tag_lock_emits_the_immutable_harn_revision() {
    let root = tempdir().expect("tempdir");
    write_fixture(
        root.path(),
        None,
        &format!("git+https://github.com/burin-labs/harn?tag={HARN_VERSION}#{REVISION}"),
    );

    let actual = provenance(root.path()).expect("release provenance");
    assert_eq!(actual.version, HARN_VERSION);
    assert_eq!(actual.revision, REVISION);
}

#[test]
fn runtime_identity_requires_exactly_one_vm() {
    let root = tempdir().unwrap();
    let source = format!("git+https://github.com/burin-labs/harn?tag={HARN_VERSION}#{REVISION}");
    write_fixture(root.path(), None, &source);
    let path = root.path().join("Cargo.lock");
    let lock = fs::read_to_string(&path).unwrap();
    fs::write(&path, lock.replace("\"harn-vm\"", "\"harn-clock\"")).unwrap();
    assert!(provenance(root.path()).unwrap_err().contains("found 0"));
    let other = "fedcba9876543210fedcba9876543210fedcba98";
    let second_vm = format!("\n[[package]]\nname = \"harn-vm\"\nversion = \"1.0.0\"\nsource = \"git+https://github.com/burin-labs/harn?rev={other}#{other}\"\n");
    fs::write(&path, format!("{lock}{second_vm}")).unwrap();
    assert!(provenance(root.path()).unwrap_err().contains("found 2"));
}

#[test]
fn prerelease_revision_pin_requires_the_exact_lock_revision() {
    let root = tempdir().expect("tempdir");
    write_fixture(
        root.path(),
        Some(REVISION),
        &format!("git+https://github.com/burin-labs/harn?rev={REVISION}#{REVISION}"),
    );

    assert_eq!(
        provenance(root.path())
            .expect("revision provenance")
            .revision,
        REVISION
    );
}

#[test]
fn tag_pin_cannot_launder_a_different_release() {
    let root = tempdir().expect("tempdir");
    write_fixture(
        root.path(),
        None,
        &format!("git+https://github.com/burin-labs/harn?tag=v0.10.23#{REVISION}"),
    );

    let error = provenance(root.path()).expect_err("wrong tag must fail");
    assert!(error.contains(&format!("tag={HARN_VERSION}")), "{error}");
}

#[test]
fn revision_pin_cannot_launder_a_different_immutable_source() {
    let root = tempdir().expect("tempdir");
    let other = "fedcba9876543210fedcba9876543210fedcba98";
    write_fixture(
        root.path(),
        Some(REVISION),
        &format!("git+https://github.com/burin-labs/harn?rev={other}#{other}"),
    );

    let error = provenance(root.path()).expect_err("wrong revision must fail");
    assert!(error.contains("rev="), "{error}");
}

#[test]
fn source_kinds_project_the_names_the_build_stamp_emits() {
    let release = build_support::HarnSourceKind::ReleasePin;
    let linked = build_support::HarnSourceKind::SourceLinked {
        root: "/checkouts/harn".to_string(),
    };

    assert_eq!(release.as_str(), "release_pin");
    assert_eq!(release.root(), "");
    assert_eq!(linked.as_str(), "source_linked");
    assert_eq!(linked.root(), "/checkouts/harn");
}

/// bc: a revision-pinned build must record the version it COMPILES, not the
/// release label.
///
/// `.harn-version` names the last release. A candidate commit is by definition
/// not one, so recording the label makes Burin disagree with the `harn-vm` it
/// just linked, and `prepared_headless_coding_run` refuses the run as stale
/// provenance. Revert the revision arm to the `.harn-version` label and this
/// goes red.
#[test]
fn a_revision_pinned_build_records_the_version_it_compiles() {
    let root = tempdir().expect("tempdir");
    let source = format!("git+https://github.com/burin-labs/harn?rev={REVISION}#{REVISION}");
    fs::write(
        root.path().join(".harn-version"),
        format!("{HARN_VERSION}\n"),
    )
    .expect("version");
    fs::write(root.path().join(".harn-revision"), format!("{REVISION}\n")).expect("revision");
    // The candidate is AHEAD of the release label, which is the whole point of
    // pinning a revision: 9.9.10-dev is what `harn_vm::HARN_VERSION` will be.
    fs::write(
        root.path().join("Cargo.lock"),
        format!(
            "version = 4\n\n[[package]]\nname = \"harn-vm\"\nversion = \"9.9.10-dev\"\nsource = \"{source}\"\n"
        ),
    )
    .expect("write lock");

    let actual = provenance(root.path()).expect("revision provenance");

    assert_eq!(
        actual.version, "9.9.10-dev",
        "a revision pin must record the resolved harn-vm version, not the release label"
    );
    assert_ne!(
        actual.version, HARN_VERSION,
        "recording the release label is the defect: the runtime then calls the truth stale"
    );
    assert_eq!(actual.revision, REVISION);
}

/// The negative control. A release build still records the release label, so
/// the fix above cannot have quietly changed what a tagged build reports.
#[test]
fn a_tag_pinned_build_still_records_the_release_label() {
    let root = tempdir().expect("tempdir");
    write_fixture(
        root.path(),
        None,
        &format!("git+https://github.com/burin-labs/harn?tag={HARN_VERSION}#{REVISION}"),
    );

    assert_eq!(
        provenance(root.path()).expect("release").version,
        HARN_VERSION
    );
}

/// bc: naming a Harn checkout must not, by itself, stamp a source-linked build.
///
/// `BURIN_HARN_SOURCE_ROOT` redirects the provider catalog and nothing else, so
/// a build that set it compiled `harn-vm` from the release pin while the stamp
/// named the checkout's commit. Remove the revision comparison in
/// `verify_source_link` and this goes red: the partial redirect resolves
/// instead of being refused.
#[test]
fn a_partial_source_redirect_is_refused_instead_of_stamped() {
    let root = tempdir().expect("tempdir");
    let checkout_head = "fedcba9876543210fedcba9876543210fedcba98";
    write_fixture(
        root.path(),
        None,
        &format!("git+https://github.com/burin-labs/harn?tag={HARN_VERSION}#{REVISION}"),
    );

    let error = build_support::verify_source_link(
        root.path(),
        checkout_head,
        &root.path().join("Cargo.lock"),
    )
    .expect_err("a build whose harn-vm came from the pin is not source-linked");

    // The refusal has to name BOTH revisions, or the reader cannot tell which
    // half of the build is the one that did not move.
    assert!(error.contains(checkout_head), "{error}");
    assert!(error.contains(REVISION), "{error}");
    assert!(error.contains("repin-harn.ts"), "{error}");
}

/// The positive control. Once the pin names the checkout's own commit the
/// redirect is real, and the build records the version that commit compiles.
///
/// Without this arm the refusal above would pass just as well if
/// `verify_source_link` refused everything, which would block every
/// source-linked build instead of only the dishonest ones.
#[test]
fn a_source_link_the_lockfile_confirms_records_the_compiled_version() {
    let root = tempdir().expect("tempdir");
    let source = format!("git+https://github.com/burin-labs/harn?rev={REVISION}#{REVISION}");
    fs::write(
        root.path().join(".harn-version"),
        format!("{HARN_VERSION}\n"),
    )
    .expect("version");
    fs::write(
        root.path().join("Cargo.lock"),
        format!(
            "version = 4\n\n[[package]]\nname = \"harn-vm\"\nversion = \"9.9.10-dev\"\nsource = \"{source}\"\n"
        ),
    )
    .expect("write lock");

    let version =
        build_support::verify_source_link(root.path(), REVISION, &root.path().join("Cargo.lock"))
            .expect("a lock-confirmed source link must resolve");

    assert_eq!(version, "9.9.10-dev");
}
