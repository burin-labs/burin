use std::fs;
use std::path::Path;

use toml::Value;
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnBuildProvenance {
    pub version: String,
    pub revision: String,
    pub source: HarnSourceKind,
}

/// Where this build's Harn identity came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HarnSourceKind {
    /// The released tag named by `.harn-version`, verified against the
    /// Cargo.lock pin. The `version` is the release label.
    ReleasePin,
    /// A local Harn checkout linked directly into this build. The `version` is
    /// the version the linked source declares — not the `.harn-version` label,
    /// which stays at the last release. The revision is that checkout's HEAD.
    SourceLinked { root: String },
}

impl HarnSourceKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            HarnSourceKind::ReleasePin => "release_pin",
            HarnSourceKind::SourceLinked { .. } => "source_linked",
        }
    }

    pub fn root(&self) -> &str {
        match self {
            HarnSourceKind::ReleasePin => "",
            HarnSourceKind::SourceLinked { root } => root,
        }
    }
}

/// Prove that the `harn-vm` this build COMPILES came from `root`, and return
/// the version it will report.
///
/// `BURIN_HARN_SOURCE_ROOT` names a checkout, but naming one does not redirect
/// anything. Cargo resolves `harn-vm` from the pin in `crates/burin-tui`, and
/// neither redirect mechanism can move it to a local path: a `[patch]` keyed by
/// the bare repository URL does not match a `tag =` or `rev =` pinned
/// dependency, and a `paths` override is documented as unable to change the
/// dependency graph, which a candidate ahead of the release always does.
///
/// So a build that set the variable once got a stamp reading `source_linked`
/// at the checkout's commit while the VM, the parser, and every other crate
/// still came from the release tag. The binary claimed a provenance it did not
/// have, and the runtime then refused it, because
/// `prepared_headless_coding_run` compares the recorded version against the
/// `harn-vm` actually linked in.
///
/// The lockfile is the witness. It records the revision Cargo resolved for
/// `harn-vm`, so a source-linked build is real exactly when that revision is
/// the checkout's HEAD — which is what repinning to a pushed commit produces.
/// Anything else is a partial redirect, and this refuses it by name instead of
/// stamping a claim the binary cannot support.
pub fn verify_source_link(
    root: &Path,
    checkout_revision: &str,
    lock_path: &Path,
) -> Result<String, String> {
    let lock = fs::read_to_string(lock_path)
        .map_err(|error| format!("could not read {}: {error}", lock_path.display()))?;
    let resolved = resolve_harn_source(&lock)?;
    if resolved.revision == checkout_revision {
        return Ok(resolved.resolved_version);
    }
    Err(format!(
        "BURIN_HARN_SOURCE_ROOT names {root}, whose HEAD is {checkout_revision}, but this build          compiles harn-vm from {resolved_revision} (the {pin_kind} pin in crates/burin-tui).          Setting the variable redirects nothing; every Harn crate, the VM included, still comes          from the pin, so a `source_linked` stamp would name a commit this binary does not contain. Repin to the pushed commit first:          `node scripts/repin-harn.ts <version> --source-revision {checkout_revision}`, which          rewrites every crate pin and refreshes {lock_display}.",
        root = root.display(),
        resolved_revision = resolved.revision,
        pin_kind = match resolved.pin_kind {
            HarnPinKind::Tag => "tag",
            HarnPinKind::Revision => "rev",
        },
        lock_display = lock_path.display(),
    ))
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct ParsedHarnSource {
    pin_kind: HarnPinKind,
    pin_value: String,
    revision: String,
    /// The version Cargo RESOLVED for `harn-vm`, read back from the lock.
    ///
    /// This is the version that will compile in as `harn_vm::HARN_VERSION`. It
    /// is the only version a revision-pinned build may record, because
    /// `.harn-version` names the last RELEASE and a candidate commit is by
    /// definition not one.
    resolved_version: String,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum HarnPinKind {
    Tag,
    Revision,
}

pub fn load_harn_build_provenance(
    version_path: &Path,
    revision_path: &Path,
    lock_path: &Path,
) -> Result<HarnBuildProvenance, String> {
    let version = read_required(version_path, ".harn-version")?;
    let expected_revision = read_optional_revision(revision_path)?;
    let lock = fs::read_to_string(lock_path)
        .map_err(|error| format!("could not read {}: {error}", lock_path.display()))?;
    let source = resolve_harn_source(&lock)?;

    match expected_revision {
        Some(expected_revision) => {
            if source.pin_kind != HarnPinKind::Revision || source.pin_value != expected_revision {
                return Err(format!(
                    "Harn Cargo.lock pin must use rev={expected_revision} while .harn-revision is active; found {:?}={}",
                    source.pin_kind, source.pin_value
                ));
            }
        }
        None => {
            if source.pin_kind != HarnPinKind::Tag || source.pin_value != version {
                return Err(format!(
                    "Harn Cargo.lock pin must use tag={version} while no .harn-revision is active; found {:?}={}",
                    source.pin_kind, source.pin_value
                ));
            }
        }
    }

    // A revision pin is a candidate commit, so `.harn-version` is the WRONG
    // label to record: it names the last release, while the `harn-vm` this
    // build compiles carries the candidate's own version. Recording the label
    // is what made the product refuse its own build, because
    // `prepared_headless_coding_run` compares what Burin recorded against
    // `harn_vm::bytecode_cache::HARN_VERSION` and correctly called the release
    // label stale. Read the version back from the package Cargo resolved.
    let recorded_version = match source.pin_kind {
        HarnPinKind::Tag => version,
        HarnPinKind::Revision => source.resolved_version,
    };

    Ok(HarnBuildProvenance {
        version: recorded_version,
        revision: source.revision,
        source: HarnSourceKind::ReleasePin,
    })
}

fn read_required(path: &Path, label: &str) -> Result<String, String> {
    let value = fs::read_to_string(path)
        .map_err(|error| format!("could not read {} at {}: {error}", label, path.display()))?
        .trim()
        .to_string();
    if value.is_empty() {
        return Err(format!("{} at {} is empty", label, path.display()));
    }
    Ok(value)
}

fn read_optional_revision(path: &Path) -> Result<Option<String>, String> {
    if !path.exists() {
        return Ok(None);
    }
    let revision = read_required(path, ".harn-revision")?;
    if !is_full_lowercase_sha(&revision) {
        return Err(format!(
            ".harn-revision at {} must be one 40-character lowercase commit SHA, got {revision}",
            path.display()
        ));
    }
    Ok(Some(revision))
}

fn resolve_harn_source(lock: &str) -> Result<ParsedHarnSource, String> {
    let parsed: Value = toml::from_str(lock)
        .map_err(|error| format!("could not parse Cargo.lock as TOML: {error}"))?;
    let packages = parsed
        .get("package")
        .and_then(Value::as_array)
        .ok_or_else(|| "Cargo.lock has no package array".to_string())?;
    // Runtime provenance follows exactly one VM, not separately versioned leaves.
    let candidates: Vec<_> = packages
        .iter()
        .filter(|package| package.get("name").and_then(Value::as_str) == Some("harn-vm"))
        .collect();
    let [package] = candidates.as_slice() else {
        return Err(format!(
            "Cargo.lock requires exactly one harn-vm; found {}",
            candidates.len()
        ));
    };
    let resolved_version = package
        .get("version")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|version| !version.is_empty())
        .ok_or_else(|| "Cargo.lock harn-vm has no resolved version".to_string())?
        .to_string();
    let mut source = package
        .get("source")
        .and_then(Value::as_str)
        .ok_or_else(|| "Cargo.lock harn-vm has no git source".to_string())
        .and_then(parse_harn_source)?
        .ok_or_else(|| "Cargo.lock harn-vm has no burin-labs/harn git source".to_string())?;
    source.resolved_version = resolved_version;
    Ok(source)
}

fn parse_harn_source(source: &str) -> Result<Option<ParsedHarnSource>, String> {
    let Some(url) = source.strip_prefix("git+") else {
        return Ok(None);
    };
    let parsed =
        Url::parse(url).map_err(|error| format!("invalid Cargo git source {source}: {error}"))?;
    let repository_path = parsed.path().trim_end_matches('/').trim_end_matches(".git");
    if parsed.scheme() != "https"
        || parsed.host_str() != Some("github.com")
        || repository_path != "/burin-labs/harn"
    {
        return Ok(None);
    }

    let revision = parsed
        .fragment()
        .filter(|value| is_full_lowercase_sha(value))
        .ok_or_else(|| format!("Harn Cargo source has no full immutable revision: {source}"))?
        .to_string();
    let mut tag = None;
    let mut requested_revision = None;
    for (key, value) in parsed.query_pairs() {
        match key.as_ref() {
            "tag" => tag = Some(value.into_owned()),
            "rev" => requested_revision = Some(value.into_owned()),
            _ => {}
        }
    }

    match (tag, requested_revision) {
        (Some(tag), None) if !tag.is_empty() => Ok(Some(ParsedHarnSource {
            pin_kind: HarnPinKind::Tag,
            pin_value: tag,
            revision,
            resolved_version: String::new(),
        })),
        (None, Some(requested_revision)) if is_full_lowercase_sha(&requested_revision) => {
            if requested_revision != revision {
                return Err(format!(
                    "Harn Cargo source revision differs between rev query and immutable fragment: {source}"
                ));
            }
            Ok(Some(ParsedHarnSource {
                pin_kind: HarnPinKind::Revision,
                pin_value: requested_revision,
                revision,
                resolved_version: String::new(),
            }))
        }
        _ => Err(format!(
            "Harn Cargo source must carry exactly one supported tag or rev pin: {source}"
        )),
    }
}

fn is_full_lowercase_sha(value: &str) -> bool {
    value.len() == 40
        && value.bytes().all(|byte| {
            byte.is_ascii_digit() || (byte.is_ascii_lowercase() && byte.is_ascii_hexdigit())
        })
}
