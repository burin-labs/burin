//! The structural half of #6472: every subcommand has decided whether it
//! records what it mutates.
//!
//! Slices 1 and 2 enrolled the measured offenders. The defect underneath them
//! is that **nothing stopped the next one** — audit coverage was a convention,
//! invisible until someone measured it, and a new mutating subcommand could
//! land unrecorded without anything going red.
//!
//! This module owns the manifest that closes that. It is deliberately *not* a
//! shape check: writes happen through arbitrary dependencies and through
//! shelled-out binaries like `harn session import`, and "is this call inside a
//! `record_mutation` closure" is not a relation any grep can evaluate. A green
//! grep would prove nothing, which is worse than no check at all.
//!
//! So the manifest carries the decision, and two checks enforce it:
//!
//! 1. **Completeness** (this module, and cheap): every name in [`SUBCOMMANDS`]
//!    appears exactly once, and every row either declares cases to exercise or
//!    an exemption with a reason. This is the ratchet — a new subcommand cannot
//!    reach `main` without someone writing a row, and writing a row means
//!    deciding whether it mutates.
//! 2. **Behavior** (`app/tests/mutation_coverage.rs`, and expensive): each
//!    exercised case runs in a sandbox under a full before/after file
//!    inventory, and the measured delta must match what the row claims.
//!
//! Exemptions are debt with a name attached, not a free pass, so
//! [`exemption_report`] renders them for the behavioral test to print on every
//! run. A list nobody sees is a list that grows.

use serde::Deserialize;

use crate::cli::SUBCOMMANDS;

/// The checked-in manifest, compiled in so a moved file is a build error
/// rather than a silently empty check.
const MANIFEST_JSON: &str = include_str!("../mutation-coverage.json");

/// What the measurement must show for one argv.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Expectation {
    /// Leaves a durable delta, and a receipt naming a path inside it.
    Records,
    /// Leaves no durable delta, and writes no receipt.
    ReadOnly,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CoverageCase {
    /// Seed an initialized Git worktree before the measurement starts.
    #[serde(default)]
    pub setup_git: bool,
    /// A typed product fixture whose command needs values produced by setup.
    #[serde(default)]
    pub fixture: Option<CoverageFixture>,
    /// Runs to perform before the measurement starts, for cases with a
    /// precondition — `approvals revoke` needs a rule to revoke, and seeding
    /// one is itself a mutation. Setup runs before the before-inventory is
    /// taken, so its writes are part of the baseline rather than the delta.
    #[serde(default)]
    pub setup: Vec<Vec<String>>,
    pub argv: Vec<String>,
    pub expect: Expectation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CoverageFixture {
    /// Preview and confirm a restore that overwrites and deletes source files.
    CheckpointRevert,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CoverageRow {
    pub name: String,
    #[serde(default)]
    pub cases: Vec<CoverageCase>,
    /// Why this subcommand is not exercised. Mutually exclusive with `cases`.
    #[serde(default)]
    pub exempt: Option<String>,
}

impl CoverageRow {
    #[must_use]
    pub fn is_exempt(&self) -> bool {
        self.exempt.is_some()
    }
}

/// The manifest shape this module knows how to read. Bumped alongside any
/// change to the row vocabulary, so an older reader refuses a newer file
/// instead of silently ignoring fields it does not understand.
const SCHEMA_VERSION: u32 = 3;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    schema_version: u32,
    subcommands: Vec<CoverageRow>,
}

/// Every manifest row, in file order.
///
/// A parse failure panics rather than degrading to an empty list: an empty
/// manifest would make the completeness check pass by covering nothing, which
/// is exactly the vacuous-gate failure this module exists to prevent.
#[must_use]
pub fn rows() -> Vec<CoverageRow> {
    let manifest: Manifest =
        serde_json::from_str(MANIFEST_JSON).expect("mutation-coverage.json is malformed");
    assert_eq!(
        manifest.schema_version, SCHEMA_VERSION,
        "mutation-coverage.json declares schema {} but this reader understands {SCHEMA_VERSION}",
        manifest.schema_version
    );
    manifest.subcommands
}

/// Rows that declare argv to run, paired with their cases.
#[must_use]
pub fn exercised() -> Vec<CoverageRow> {
    rows().into_iter().filter(|row| !row.is_exempt()).collect()
}

/// The exemption list, rendered for printing. Visible on every behavioral run
/// so the debt stays in front of whoever is reading the output.
#[must_use]
pub fn exemption_report() -> String {
    let exempt: Vec<CoverageRow> = rows().into_iter().filter(CoverageRow::is_exempt).collect();
    let mut lines = vec![format!(
        "{} of {} subcommands are exempt from mutation-coverage measurement:",
        exempt.len(),
        SUBCOMMANDS.len()
    )];
    for row in &exempt {
        lines.push(format!(
            "  {:<14} {}",
            row.name,
            row.exempt.as_deref().unwrap_or_default()
        ));
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    /// The ratchet. A new subcommand cannot land without a row, and a deleted
    /// one cannot leave a stale row behind.
    #[test]
    fn every_subcommand_has_decided_whether_it_records() {
        let catalog: BTreeSet<&str> = SUBCOMMANDS.iter().map(|info| info.name).collect();
        let manifest: BTreeSet<String> = rows().into_iter().map(|row| row.name).collect();
        let manifest_names: BTreeSet<&str> = manifest.iter().map(String::as_str).collect();

        let missing: Vec<&&str> = catalog.difference(&manifest_names).collect();
        assert!(
            missing.is_empty(),
            "these subcommands have no mutation-coverage row. Add one to \
             crates/burin-tui/headless/mutation-coverage.json declaring either the argv to \
             exercise or an exemption with a reason: {missing:?}"
        );

        let stale: Vec<&&str> = manifest_names.difference(&catalog).collect();
        assert!(
            stale.is_empty(),
            "these mutation-coverage rows name subcommands that no longer exist: {stale:?}"
        );
    }

    #[test]
    fn the_manifest_names_each_subcommand_once() {
        let mut seen = BTreeSet::new();
        for row in rows() {
            assert!(
                seen.insert(row.name.clone()),
                "{} appears twice in mutation-coverage.json",
                row.name
            );
        }
    }

    /// Every row is a real decision: exercised with cases, or exempt with a
    /// reason. A row that is neither would silently cover nothing.
    #[test]
    fn every_row_is_exercised_or_exempt_with_a_reason() {
        for row in rows() {
            match (&row.exempt, row.cases.is_empty()) {
                (Some(reason), true) => assert!(
                    reason.len() > 20,
                    "{}: an exemption needs a reason someone can act on, got {reason:?}",
                    row.name
                ),
                (None, false) => {
                    for case in &row.cases {
                        assert_eq!(
                            case.argv.first().map(String::as_str),
                            Some(row.name.as_str()),
                            "{}: a case's argv must start with its own subcommand, got {:?}",
                            row.name,
                            case.argv
                        );
                        if case.fixture == Some(CoverageFixture::CheckpointRevert) {
                            assert!(case.setup_git, "checkpoint restore requires a Git fixture");
                            assert_eq!(case.argv, ["checkpoint", "revert"]);
                            assert_eq!(case.expect, Expectation::Records);
                            assert!(
                                case.setup.is_empty(),
                                "the typed fixture owns restore setup"
                            );
                        }
                    }
                }
                (Some(_), false) => panic!(
                    "{}: exempt rows must not also declare cases — pick one",
                    row.name
                ),
                (None, true) => panic!(
                    "{}: neither exercised nor exempt. Declare argv to run, or an exemption \
                     with a reason.",
                    row.name
                ),
            }
        }
    }

    /// The check is worth having only if it actually exercises something. If
    /// the exercised set ever empties out, the manifest has become decoration.
    #[test]
    fn the_manifest_still_exercises_the_enrolled_subsystems() {
        let names: BTreeSet<String> = exercised().into_iter().map(|row| row.name).collect();
        for enrolled in ["approvals", "permissions", "env"] {
            assert!(
                names.contains(enrolled),
                "{enrolled} is enrolled in the mutation ledger but no longer exercised; \
                 exempting it would make the coverage check vacuous for the one subsystem \
                 #6472 proved was broken"
            );
        }
        assert!(
            exercised().iter().any(|row| row
                .cases
                .iter()
                .any(|case| case.expect == Expectation::Records)),
            "no exercised case expects a receipt; the check would only ever prove absence"
        );
        assert!(
            exercised().iter().any(|row| row
                .cases
                .iter()
                .any(|case| case.fixture == Some(CoverageFixture::CheckpointRevert))),
            "checkpoint restore must measure changed source files, not just safety metadata"
        );
    }
}
