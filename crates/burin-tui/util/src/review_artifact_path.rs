//! Whether a reviewer would be asked to read a file, or only told it changed.
//!
//! The lists are data, not code, and they live in
//! `spec/review-artifact-paths.json`. `scripts/lib/review-trigger.ts` reads the
//! same file, so the preflight's stand-down and the reviewer's ingest cannot
//! disagree about what counts as an artifact. Both test suites read the vectors
//! in that file.
//!
//! This is a classification, never a silence. A file classified `Artifact` is
//! named to the review and recorded in the receipt with the reason it was not
//! ingested. The failure this exists to prevent is the opposite: a review that
//! spent its whole budget on two megabytes of a data file and never reached the
//! command that wrote it, reporting a denominator that made it look like it had
//! seen the change.

use std::sync::OnceLock;

use serde::Deserialize;

/// The policy as it is written in the spec file.
#[derive(Debug, Deserialize)]
struct ArtifactPolicy {
    suffixes: Vec<String>,
    segments: Vec<String>,
    #[serde(rename = "pathRules")]
    path_rules: Vec<ArtifactPathRule>,
    verified: Vec<VerifiedPath>,
}

/// An exact path the generated-artifact registry does not own, and what proves it.
#[derive(Debug, Deserialize)]
struct VerifiedPath {
    path: String,
    why: String,
}

/// The guarded groups of `scripts/lib/generated-artifacts.ts`, as projected for review.
#[derive(Debug, Deserialize)]
struct RegistryProjection {
    artifacts: Vec<RegistryArtifact>,
}

#[derive(Debug, Deserialize)]
struct RegistryArtifact {
    path: String,
    generator: String,
    check: String,
}

#[derive(Debug, Deserialize)]
struct ArtifactPathRule {
    prefix: String,
    suffix: String,
}

const POLICY_JSON: &str = include_str!("../../../../spec/review-artifact-paths.json");
const REGISTRY_JSON: &str =
    include_str!("../../../../spec/review-verified-artifacts.generated.json");

fn registry() -> &'static RegistryProjection {
    static REGISTRY: OnceLock<RegistryProjection> = OnceLock::new();
    REGISTRY.get_or_init(|| {
        serde_json::from_str(REGISTRY_JSON).expect(
            "spec/review-verified-artifacts.generated.json is part of this binary and must parse",
        )
    })
}

fn policy() -> &'static ArtifactPolicy {
    static POLICY: OnceLock<ArtifactPolicy> = OnceLock::new();
    POLICY.get_or_init(|| {
        let policy: ArtifactPolicy = serde_json::from_str(POLICY_JSON)
            .expect("spec/review-artifact-paths.json is part of this binary and must parse");
        assert!(
            policy.path_rules.iter().all(|rule| {
                rule.prefix.starts_with('/')
                    && rule.prefix.ends_with('/')
                    && rule.prefix.len() >= 3
                    && !rule.suffix.trim().is_empty()
            }),
            "scoped artifact rules must name a directory prefix and nonempty suffix"
        );
        policy
    })
}

/// What a changed path is, for the purpose of deciding whether to read it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ChangedFileKind {
    /// Read it. A finding can be made about it and belongs on it.
    Source,
    /// Name it, do not read it. A finding about it belongs on its producer.
    Artifact,
}

impl ChangedFileKind {
    /// The word the receipt and the prompt both use, so they cannot diverge.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Source => "source",
            Self::Artifact => "artifact",
        }
    }
}

/// Classify one changed path against the shared policy.
///
/// Matching is on the path with a leading slash prepended so a segment anchors
/// on component boundaries: `/generated/` must not fire on `src/generated-names.ts`.
/// Scoped rules require both their directory prefix and filename suffix.
#[must_use]
pub fn classify_changed_path(path: &str) -> ChangedFileKind {
    if verification(path).is_some() {
        return ChangedFileKind::Artifact;
    }
    let normalized = format!("/{}", path.trim_start_matches('/'));
    let policy = policy();
    if policy.path_rules.iter().any(|rule| {
        normalized.starts_with(rule.prefix.as_str()) && normalized.ends_with(rule.suffix.as_str())
    }) {
        return ChangedFileKind::Artifact;
    }
    if policy
        .segments
        .iter()
        .any(|segment| normalized.contains(segment.as_str()))
    {
        return ChangedFileKind::Artifact;
    }
    if policy
        .suffixes
        .iter()
        .any(|suffix| normalized.ends_with(suffix.as_str()))
    {
        return ChangedFileKind::Artifact;
    }
    ChangedFileKind::Source
}

/// What already proves an artifact, when a mechanism does.
///
/// A verified artifact is named to the review with its line counts and this
/// reason instead of its content. Its correctness is decided by the mechanism,
/// so the review spends its budget on the producer that is in the same change.
#[must_use]
pub fn verification(path: &str) -> Option<String> {
    let path = path.trim_start_matches('/');
    if let Some(entry) = policy().verified.iter().find(|entry| entry.path == path) {
        return Some(entry.why.clone());
    }
    registry()
        .artifacts
        .iter()
        .find(|artifact| match artifact.path.strip_suffix('/') {
            Some(directory) => path
                .strip_prefix(directory)
                .is_some_and(|rest| rest.starts_with('/')),
            None => artifact.path == path,
        })
        .map(|artifact| {
            format!(
                "generated by {} and drift-checked by the `{}` job",
                artifact.generator, artifact.check
            )
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, Deserialize)]
    struct Vector {
        path: String,
        artifact: bool,
        why: String,
    }

    #[derive(Debug, Deserialize)]
    struct Vectors {
        vectors: Vec<Vector>,
    }

    #[test]
    fn matches_the_shared_specification_vectors() {
        let table: Vectors =
            serde_json::from_str(POLICY_JSON).expect("the shared vector table parses");
        assert!(
            table.vectors.len() >= 10,
            "a vector table this small would pass vacuously: {} entries",
            table.vectors.len()
        );
        // Both answers have to be exercised, or a classifier hard-wired to one
        // of them passes the whole table.
        assert!(table.vectors.iter().any(|vector| vector.artifact));
        assert!(table.vectors.iter().any(|vector| !vector.artifact));
        for vector in &table.vectors {
            let expected = if vector.artifact {
                ChangedFileKind::Artifact
            } else {
                ChangedFileKind::Source
            };
            assert_eq!(
                classify_changed_path(&vector.path),
                expected,
                "{}: {}",
                vector.path,
                vector.why
            );
        }
    }

    #[test]
    fn a_generated_segment_does_not_fire_on_a_name_that_starts_with_it() {
        assert_eq!(
            classify_changed_path("src/generated-names.ts"),
            ChangedFileKind::Source
        );
        assert_eq!(
            classify_changed_path("src/generated/names.ts"),
            ChangedFileKind::Artifact
        );
    }

    #[test]
    fn a_registry_artifact_names_the_job_that_proves_it() {
        assert_eq!(
            verification("Sources/BurinCore/Resources/provider-catalog/provider-catalog.json").as_deref(),
            Some("generated by scripts/generate-model-catalog.ts and drift-checked by the `model-catalog` job")
        );
        // A directory entry anchors on a component boundary.
        assert_eq!(
            verification("Sources/BurinCore/Resources/provider-catalog-notes.md"),
            None
        );
        assert_eq!(verification("crates/burin-tui/Cargo.toml"), None);
    }

    #[test]
    fn a_leading_slash_does_not_change_the_answer() {
        assert_eq!(
            classify_changed_path("/pnpm-lock.yaml"),
            classify_changed_path("pnpm-lock.yaml")
        );
    }
}
