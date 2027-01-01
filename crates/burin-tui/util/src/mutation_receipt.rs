//! The one owner of **mutation receipts**: a durable record that some
//! privileged, audit-relevant change was made to durable state.
//!
//! # Why this exists
//!
//! Burin already had run records, but they were wired to the agent loop's
//! prepared-run contract — `.burin/run-authority/<intent>.ndjson` is minted
//! inside the headless engine driver and no non-engine subcommand can reach it
//! by construction. That draws the receipt boundary around *runs under the
//! engine*, and the set of privileged operations a user can perform is larger
//! than that set. Revoking a remembered security approval — the rule that
//! decides whether a tool call prompts at all — mutated the user policy and
//! left nothing else behind anywhere on disk (#6472).
//!
//! The boundary this module draws is **"mutates durable state"**, not "runs
//! under the engine". Nothing here routes a subcommand through the agent loop
//! to earn a record, and nothing here reads a subcommand's dispatch class:
//! `implemented` / `engine-driven` / `harn-delegated` describes *how a
//! subcommand dispatches*, never *whether it records*, and the two measured
//! identically in #6472.
//!
//! # Enrolling a subsystem
//!
//! Wrap the write in [`record_mutation`] at the seam that owns the artifact,
//! not at each command that calls it:
//!
//! ```no_run
//! # use std::path::Path;
//! # use burin_tui_util::mutation_receipt::{record_mutation, MutationIntent, ArtifactPlan};
//! # fn save(_: &Path) -> anyhow::Result<()> { Ok(()) }
//! # fn demo(project_root: &Path, policy_path: &Path) -> anyhow::Result<()> {
//! record_mutation(
//!     project_root,
//!     MutationIntent {
//!         subsystem: "permission-policy",
//!         action: "rule.remove",
//!         target_kind: "policy-rule",
//!         target_id: "allow-a728d03b",
//!         scope: "user",
//!     },
//!     ArtifactPlan::Known(&[policy_path]),
//!     |_| save(policy_path),
//! )
//! # }
//! ```
//!
//! The closure form is the point: the before-digest is taken immediately
//! before the mutation runs and the after-digest immediately after, so a
//! receipt cannot drift from the write it describes and an enrolled seam
//! cannot forget to emit one.
//!
//! A **delegated** mutation — one the pinned Harn binary performs, where the
//! written path is only known from the delegate's own result — uses
//! [`ArtifactPlan::Deferred`]. The closure reports discovered paths even on
//! partial failure. It records a real after-digest and
//! an explicitly [`ArtifactState::Unobserved`] before-state, rather than
//! predicting Harn's layout or pretending to a prior observation it never
//! made.
//!
//! # Sink
//!
//! One filename, one schema, one mechanically-derived location:
//! **`<owning .burin>/receipts/mutations.ndjson`**, where the owning `.burin`
//! is the `.burin` directory the planned artifacts live under, or the scope
//! root's `.burin` when artifacts live outside one or are deferred. A user-layer policy
//! edit therefore lands in `~/.burin/receipts/mutations.ndjson` and a
//! workspace-layer edit in `<project>/.burin/receipts/mutations.ndjson`: the
//! ledger sits beside the thing it records, so auditing a `.burin` root does
//! not require knowing which working directory the operator happened to be in.
//!
//! Enrolled today: the permission/approval store, the worktree-lifecycle
//! plan writes, checkpoint restores, and the delegated `sessions export` / `sessions import`.
//!
//! Still parallel: the lifecycle subsystem's own
//! `.burin/worktree-lifecycle-runs.jsonl` (which records shell execution, not
//! a single artifact's bytes) and the harnpack import receipts.
//!
//! # What forces the next subsystem to enroll
//!
//! Enrollments are instances; the defect was that nothing stopped the *next*
//! unrecorded mutation. `crates/burin-tui/headless/mutation-coverage.json`
//! carries a row per subcommand, and two checks keep it honest: a completeness
//! ratchet in `burin_tui_headless::mutation_coverage` means a new subcommand
//! cannot land without deciding whether it records, and
//! `crates/burin-tui/app/tests/mutation_coverage.rs` measures each exercised
//! case in a sandbox — full before/after file inventory — so a row that claims
//! `read-only` while writing durable state fails, and a mutation with no
//! receipt fails.

use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

use crate::burin_dir;
use crate::private_state;

/// Schema tag carried by every line, so a reader never has to guess a
/// receipt's shape from its fields.
pub const SCHEMA: &str = "burin.mutation-receipt/4";

/// Directory under the owning `.burin` that holds mutation receipts.
const RECEIPTS_DIR: &str = "receipts";

/// The append-only ledger file inside [`RECEIPTS_DIR`].
const LEDGER_FILE: &str = "mutations.ndjson";

/// What a subsystem is about to change.
///
/// Borrowed rather than owned: every field is a short label the caller already
/// has, and an intent never outlives the call that describes it.
#[derive(Debug, Clone, Copy)]
pub struct MutationIntent<'a> {
    /// The owning subsystem, e.g. `permission-policy`. Stable across releases;
    /// an auditor filters on it.
    pub subsystem: &'a str,
    /// What was done, in `noun.verb` form, e.g. `rule.add`, `approval.revoke`.
    pub action: &'a str,
    /// What kind of thing `target_id` names, e.g. `policy-rule`.
    pub target_kind: &'a str,
    /// The identifier of the changed thing within its subsystem.
    pub target_id: &'a str,
    /// Which layer/scope the change landed in, e.g. `user`, `workspace`.
    pub scope: &'a str,
}

/// Paths known before the effect, or paths only the delegate can report.
pub enum ArtifactPlan<'a> {
    Known(&'a [&'a Path]),
    Deferred,
}

/// Native file permissions are source effects even when bytes do not change.
/// A Unix mode is absent on hosts that cannot observe it; their native
/// read-only attribute is still measured rather than inferred from a digest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ArtifactPermissions {
    pub read_only: bool,
    pub unix_mode: Option<u32>,
}

impl ArtifactPermissions {
    pub(crate) fn read(permissions: &fs::Permissions) -> Self {
        #[cfg(unix)]
        let unix_mode = {
            use std::os::unix::fs::PermissionsExt;
            Some(permissions.mode() & 0o7777)
        };
        #[cfg(not(unix))]
        let unix_mode = None;
        Self {
            read_only: permissions.readonly(),
            unix_mode,
        }
    }
}

/// The state of the mutated artifact at one instant.
///
/// Tagged rather than a bag of optional fields, because the difference between
/// "we looked and it was not there" and "we did not look" is the whole value
/// of the state: an auditor that cannot tell them apart cannot tell a creation
/// from an unmeasured overwrite. Schema v1 collapsed every read failure into
/// `present: false`, which made a directory, a permission denial, and a
/// genuinely absent file indistinguishable — and made the receipt assert an
/// absence it never observed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "lowercase")]
pub enum ArtifactState {
    /// Observed, and nothing was there.
    Absent,
    /// Read in full.
    File {
        bytes: u64,
        /// `sha256:<hex>` over the artifact's exact bytes.
        digest: String,
        permissions: ArtifactPermissions,
    },
    /// The link itself, without reading its target outside the workspace.
    Symlink { target: String },
    /// Not observed. Either the ledger could not look — the path is a
    /// directory, or unreadable — or it had nothing to look at yet, because a
    /// delegated command only names the path it wrote after it has written it.
    Unobserved { reason: String },
}

impl ArtifactState {
    /// Read the artifact and digest it.
    ///
    /// A read failure never fails the mutation, but it is not silently
    /// flattened into absence either: only `NotFound` means absent, and every
    /// other error is recorded as unobserved with its kind.
    fn read(path: &Path) -> Self {
        let read = || -> std::io::Result<Self> {
            let metadata = fs::symlink_metadata(path)?;
            if metadata.file_type().is_symlink() {
                let target = fs::read_link(path)?;
                let Some(target) = target.to_str() else {
                    return Ok(Self::unobserved("the link target is not valid UTF-8"));
                };
                return Ok(Self::Symlink {
                    target: target.to_owned(),
                });
            }
            if !metadata.is_file() {
                return Ok(Self::unobserved("the artifact is not a regular file"));
            }
            let mut file = fs::File::open(path)?;
            let permissions = ArtifactPermissions::read(&file.metadata()?.permissions());
            let mut digest = Sha256::new();
            let mut buffer = [0_u8; 8192];
            let mut bytes = 0;
            loop {
                let count = file.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                digest.update(&buffer[..count]);
                bytes += count as u64;
            }
            Ok(Self::File {
                bytes,
                digest: format!("sha256:{}", hex::encode(digest.finalize())),
                permissions,
            })
        };
        match read() {
            Ok(state) => state,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Self::Absent,
            Err(error) => Self::Unobserved {
                reason: format!("could not read the artifact: {}", error.kind()),
            },
        }
    }

    /// The state of an artifact the ledger never had a chance to look at.
    fn unobserved(reason: impl Into<String>) -> Self {
        Self::Unobserved {
            reason: reason.into(),
        }
    }

    /// Whether this state is a completed observation, either way.
    #[must_use]
    pub fn is_observed(&self) -> bool {
        !matches!(self, Self::Unobserved { .. })
    }
}

/// Which process performed the mutation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Invocation {
    /// Unique per process: `<pid>-<start millis>`.
    pub id: String,
    /// Which product surface ran, e.g. `headless`, `tui`. `unknown` when no
    /// entry point declared one.
    pub surface: String,
    /// The subcommand that ran, as the host declared it. Falls back to the
    /// leading non-flag argv tokens when no host declared one — capped at two,
    /// so a value-bearing argument can never reach the ledger. Empty for an
    /// interactive session, where the process outlives any one command and
    /// `action` is what says what was done.
    pub command: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Target {
    pub kind: String,
    pub id: String,
    pub scope: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Artifact {
    /// Absent when a delegated mutation failed before naming what it wrote.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub mode: Mode,
    pub before: ArtifactState,
    pub after: ArtifactState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changed: Option<bool>,
}

/// How the receipt knows what it reports.
///
/// The distinction an auditor needs first, and the one that decides how much
/// the rest of the receipt is worth: whether this host **watched** the write
/// happen, or whether it **asked another program** to write and is repeating
/// what that program said. Both are worth recording; conflating them is not.
///
/// It is a top-level field rather than something inferred from
/// `artifact.before` being [`ArtifactState::Unobserved`], because "can I rely
/// on these digests as a before/after pair" should be answerable by reading
/// one key, not by reasoning about why a nested state is missing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// This host bracketed the write. `before` and `after` are its own
    /// observations of the same artifact, moments apart.
    Attested,
    /// This host asked another program to perform the write and reports the
    /// result. `after` is a real digest of the file the delegate named;
    /// `before` was never observable, because the path was not known until
    /// the write had already happened.
    Delegated,
    /// Known source paths and paths discovered during the same operation.
    Mixed,
}

/// Whether the mutation the receipt brackets succeeded.
///
/// A refused mutation is still recorded: an attempt to edit a managed policy
/// is exactly the kind of thing an auditor wants to see. The failure's message
/// is deliberately not carried — it can quote arbitrary caller input, and the
/// ledger must never become a place secrets accumulate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Outcome {
    Ok,
    Error,
}

/// One durable line in the mutation ledger.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MutationReceipt {
    pub schema: String,
    pub recorded_at: String,
    /// Attested or delegated — see [`Mode`]. Read this before trusting the
    /// artifact states as a matched pair.
    pub mode: Mode,
    pub invocation: Invocation,
    pub subsystem: String,
    pub action: String,
    pub target: Target,
    pub artifacts: Vec<Artifact>,
    /// True when any observed artifact changed; false only when all were
    /// observed and unchanged. Unknown observations cannot establish a no-op.
    /// Derived, but recorded so a scan does not have to compare digests.
    ///
    /// Absent when the before-state was never observed — a delegated mutation
    /// that named its artifact only after writing it cannot say whether it
    /// created or replaced, and saying either would be a guess.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changed: Option<bool>,
    pub outcome: Outcome,
}

/// Declare what this process is, once, at start up: which product surface, and
/// which subcommand it was invoked as (empty for an interactive session).
///
/// Hosts declare the command rather than letting this module read argv,
/// because argv cannot be scanned reliably: a global flag ahead of the
/// subcommand (`burin headless --project X approvals revoke`) makes a
/// positional scan either miss the command or mistake a flag's value for it.
/// The host has already parsed it.
///
/// Later calls are ignored, so a test helper or a nested host cannot rewrite
/// the identity of a process that has already recorded receipts.
pub fn declare_invocation(surface: impl Into<String>, command: impl Into<String>) {
    let _ = declared_cell().set((surface.into(), command.into()));
}

fn declared_cell() -> &'static OnceLock<(String, String)> {
    static CELL: OnceLock<(String, String)> = OnceLock::new();
    &CELL
}

fn invocation() -> Invocation {
    static ID: OnceLock<String> = OnceLock::new();
    let id = ID.get_or_init(|| {
        let millis = OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000;
        format!("{}-{millis}", std::process::id())
    });
    let declared = declared_cell().get();
    Invocation {
        id: id.clone(),
        surface: declared.map_or_else(|| "unknown".to_string(), |(surface, _)| surface.clone()),
        command: declared.map_or_else(
            || summarize_argv(std::env::args().skip(1)),
            |(_, command)| command.clone(),
        ),
    }
}

/// The leading non-flag argv tokens after the binary, at most two.
///
/// Only reached when no host declared an invocation — an embedder, or a test.
/// Two is the cap because a Burin subcommand is at most `<group> <action>`
/// (`approvals revoke`, `permissions add`), so two tokens name the command
/// while the third token onward is caller data — a rule id, a path, or, on a
/// credential subcommand, a secret. The ledger takes the name and stops.
fn now_rfc3339() -> String {
    OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .unwrap_or_default()
}

fn summarize_argv(arguments: impl Iterator<Item = String>) -> String {
    arguments
        .take_while(|token| !token.starts_with('-'))
        .take(2)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Spell an artifact path the one way the ledger records it.
///
/// Callers hand this module whatever path their own inputs produced, and those
/// spellings disagree: a policy path arriving from configuration stays as the
/// user typed it, while a lifecycle plan path is derived from an already
/// canonicalized project root. On macOS that is the difference between
/// `/var/folders/...` and `/private/var/folders/...` — the same file, recorded
/// twice under two names, so an auditor grepping the ledger for a path finds
/// only the half that happened to match.
///
/// Normalizing here rather than at each call site keeps it true for callers
/// that do not know to think about it. The artifact frequently does not exist
/// yet (that is what an `Absent` before-state means), so canonicalize the
/// deepest ancestor that does and rejoin the rest. A path that cannot be
/// resolved at all is recorded as given: a slightly inconsistent record is
/// still worth more than a refused mutation.
#[cfg(test)]
fn ledger_path_spelling(path: &Path) -> String {
    normalized_artifact_path(path)
        .to_string_lossy()
        .into_owned()
}

fn normalized_artifact_path(path: &Path) -> PathBuf {
    // Resolve the parent, never the leaf: a symlink is the artifact, not its
    // target, and deletion must retain the same spelling as its before-state.
    let mut trailing = Vec::new();
    let mut ancestor = path;
    while let Some(parent) = ancestor.parent() {
        let Some(name) = ancestor.file_name() else {
            break;
        };
        trailing.push(name);
        if let Ok(resolved) = parent.canonicalize() {
            let mut out = resolved;
            for component in trailing.iter().rev() {
                out.push(component);
            }
            return out;
        }
        ancestor = parent;
    }
    path.to_path_buf()
}

/// Record one durable-state operation, bracketing `mutate` with before/after
/// observations of every planned artifact.
///
/// `scope_root` is the project root the operation ran against; it only decides
/// where the receipt lands when planned paths live outside any `.burin`.
/// All known paths must share one owning ledger. Paths discovered inside the
/// closure have an explicitly unobserved before-state; push them as soon as
/// they are known, so a subsequent failure retains their after-observations.
///
/// The sink is reserved *before* `mutate` runs, so a host that cannot record
/// fails before it changes anything rather than after. `mutate`'s own error is
/// returned unchanged once a receipt for the failed attempt has been written.
pub fn record_mutation<T>(
    scope_root: impl AsRef<Path>,
    intent: MutationIntent<'_>,
    plan: ArtifactPlan<'_>,
    mutate: impl FnOnce(&mut Vec<PathBuf>) -> Result<T>,
) -> Result<T> {
    let scope_root = scope_root.as_ref();
    let paths = match plan {
        ArtifactPlan::Known(paths) => paths,
        ArtifactPlan::Deferred => &[],
    };
    let fallback = burin_dir::project_burin_dir(scope_root);
    let owner = paths.first().copied().unwrap_or(&fallback);
    let ledger = ledger_path(scope_root, owner);
    if paths
        .iter()
        .any(|path| ledger_path(scope_root, path) != ledger)
    {
        return Err(anyhow!(
            "one mutation receipt cannot span different owning ledgers"
        ));
    }
    let mut normalized_paths = BTreeMap::new();
    for path in paths {
        let normalized = normalized_artifact_path(path);
        let spelling = normalized
            .to_str()
            .ok_or_else(|| anyhow!("mutation artifact paths must be valid UTF-8"))?
            .to_owned();
        normalized_paths.entry(spelling).or_insert(normalized);
    }
    let mut file = reserve_ledger(scope_root, owner)?;
    let observed: BTreeMap<_, _> = normalized_paths
        .into_iter()
        .map(|(spelling, path)| {
            let before = ArtifactState::read(&path);
            (spelling, (path, before))
        })
        .collect();
    let mut discovered = Vec::new();
    let result = mutate(&mut discovered);
    let mut artifacts = BTreeMap::new();
    for (spelling, (path, before)) in observed {
        let after = ArtifactState::read(&path);
        let changed = (before.is_observed() && after.is_observed()).then_some(before != after);
        artifacts.insert(
            spelling.clone(),
            Artifact {
                path: Some(spelling),
                mode: Mode::Attested,
                before,
                after,
                changed,
            },
        );
    }
    let mut unrepresentable = Vec::new();
    for path in discovered {
        let normalized = normalized_artifact_path(&path);
        let Some(spelling) = normalized.to_str() else {
            unrepresentable.push(Artifact {
                path: None,
                mode: Mode::Delegated,
                before: ArtifactState::unobserved(
                    "the operation named this path only after writing it",
                ),
                after: ArtifactState::unobserved("the reported path is not valid UTF-8"),
                changed: None,
            });
            continue;
        };
        let spelling = spelling.to_owned();
        artifacts
            .entry(spelling.clone())
            .or_insert_with(|| Artifact {
                path: Some(spelling.clone()),
                mode: Mode::Delegated,
                before: ArtifactState::unobserved(
                    "the operation named this path only after writing it",
                ),
                after: ArtifactState::read(&normalized),
                changed: None,
            });
    }
    let mut artifacts: Vec<_> = artifacts.into_values().chain(unrepresentable).collect();
    if artifacts.is_empty() {
        artifacts.push(Artifact {
            path: None,
            mode: Mode::Delegated,
            before: ArtifactState::unobserved("the operation declared no artifact"),
            after: ArtifactState::unobserved("the operation reported no artifact"),
            changed: None,
        });
    }
    let mode = if artifacts
        .iter()
        .all(|artifact| artifact.mode == Mode::Attested)
    {
        Mode::Attested
    } else if artifacts
        .iter()
        .all(|artifact| artifact.mode == Mode::Delegated)
    {
        Mode::Delegated
    } else {
        Mode::Mixed
    };
    let changed = if artifacts
        .iter()
        .any(|artifact| artifact.changed == Some(true))
    {
        Some(true)
    } else if artifacts
        .iter()
        .all(|artifact| artifact.changed == Some(false))
    {
        Some(false)
    } else {
        None
    };

    let receipt = MutationReceipt {
        schema: SCHEMA.to_string(),
        recorded_at: now_rfc3339(),
        mode,
        invocation: invocation(),
        subsystem: intent.subsystem.to_string(),
        action: intent.action.to_string(),
        target: Target {
            kind: intent.target_kind.to_string(),
            id: intent.target_id.to_string(),
            scope: intent.scope.to_string(),
        },
        changed,
        artifacts,
        outcome: if result.is_ok() {
            Outcome::Ok
        } else {
            Outcome::Error
        },
    };
    append(&mut file, &receipt).with_context(|| {
        format!(
            "could not record the {} {} receipt to {}; durable state may already have changed",
            intent.subsystem,
            intent.action,
            ledger.display()
        )
    })?;
    result
}

/// The ledger path for a mutation of `artifact`, with its directory created.
///
/// Reserving up front is what lets a recording failure surface before the
/// mutation instead of after it.
fn reserve_ledger(scope_root: &Path, artifact: &Path) -> Result<fs::File> {
    let dir = ensure_receipts_dir(scope_root, artifact)?;
    let ledger = dir.join(LEDGER_FILE);
    let in_home = crate::paths::burin_home()
        .is_some_and(|home| home == owning_burin_dir(scope_root, artifact));
    if in_home {
        private_state::open_private_append_in_home(&ledger)
    } else {
        private_state::open_private_append(&ledger)
    }
    .map_err(Into::into)
}

/// The `.burin` directory that owns `artifact`, or the scope root's when the
/// artifact lives outside one.
pub fn owning_burin_dir(scope_root: &Path, artifact: &Path) -> PathBuf {
    artifact
        .ancestors()
        .find(|ancestor| ancestor.file_name().is_some_and(|name| name == ".burin"))
        .map(Path::to_path_buf)
        .unwrap_or_else(|| burin_dir::project_burin_dir(scope_root))
}

/// The receipts directory for a mutation of `artifact`. Does not touch disk.
#[must_use]
pub fn receipts_dir(scope_root: &Path, artifact: &Path) -> PathBuf {
    owning_burin_dir(scope_root, artifact).join(RECEIPTS_DIR)
}

/// The ledger path for a mutation of `artifact`. Does not touch disk.
#[must_use]
pub fn ledger_path(scope_root: &Path, artifact: &Path) -> PathBuf {
    receipts_dir(scope_root, artifact).join(LEDGER_FILE)
}

fn ensure_receipts_dir(scope_root: &Path, artifact: &Path) -> Result<PathBuf> {
    let owning = owning_burin_dir(scope_root, artifact);
    // The self-ignoring `.gitignore` marker belongs only to a `.burin` this
    // call was actually handed the project root for. `~/.burin` must never
    // receive it — a `*` there would ignore the user's own configuration — and
    // neither should some other project's `.burin`, whose root we were not
    // given and cannot vouch for. Those get the directory and the owner-only
    // mode, and nothing else.
    if owning == burin_dir::project_burin_dir(scope_root) {
        return burin_dir::ensure_project_burin_subdir(scope_root, RECEIPTS_DIR)
            .map_err(|error| anyhow!("failed to create {}: {error}", owning.display()));
    }
    let dir = owning.join(RECEIPTS_DIR);
    fs::create_dir_all(&dir)
        .map_err(|error| anyhow!("failed to create {}: {error}", dir.display()))?;
    private_state::restrict_dir_to_owner(&owning);
    private_state::restrict_dir_to_owner(&dir);
    Ok(dir)
}

fn append(file: &mut fs::File, receipt: &MutationReceipt) -> Result<()> {
    let mut line = serde_json::to_string(receipt)?;
    line.push('\n');
    file.lock()?;
    file.write_all(line.as_bytes())?;
    file.flush()?;
    file.unlock()?;
    Ok(())
}

/// Every receipt in a ledger, oldest first. Unparseable lines are skipped so
/// one corrupt line cannot hide the rest of the audit trail.
pub fn read_ledger(ledger: &Path) -> Vec<MutationReceipt> {
    let Ok(text) = fs::read_to_string(ledger) else {
        return Vec::new();
    };
    text.lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str::<MutationReceipt>(line).ok())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn intent(action: &str) -> MutationIntent<'_> {
        MutationIntent {
            subsystem: "test-subsystem",
            action,
            target_kind: "thing",
            target_id: "thing-1",
            scope: "workspace",
        }
    }

    #[test]
    fn records_before_and_after_digests_of_the_mutated_artifact() {
        let temp = tempfile::tempdir().expect("tempdir");
        let artifact = temp.path().join(".burin").join("thing.json");
        fs::create_dir_all(artifact.parent().expect("parent")).expect("mkdir");
        fs::write(&artifact, b"before").expect("seed");
        let permissions =
            ArtifactPermissions::read(&fs::metadata(&artifact).unwrap().permissions());

        record_mutation(
            temp.path(),
            intent("thing.update"),
            ArtifactPlan::Known(&[&artifact]),
            |_| fs::write(&artifact, b"after!").map_err(Into::into),
        )
        .expect("mutate");

        let receipts = read_ledger(&ledger_path(temp.path(), &artifact));
        assert_eq!(receipts.len(), 1);
        let receipt = &receipts[0];
        assert_eq!(receipt.schema, SCHEMA);
        assert_eq!(receipt.mode, Mode::Attested);
        assert_eq!(receipt.action, "thing.update");
        assert_eq!(receipt.outcome, Outcome::Ok);
        assert_eq!(receipt.changed, Some(true));
        assert_eq!(
            receipt.artifacts[0].before,
            ArtifactState::File {
                bytes: 6,
                digest: format!("sha256:{}", hex::encode(Sha256::digest(b"before"))),
                permissions: permissions.clone(),
            }
        );
        assert_eq!(
            receipt.artifacts[0].after,
            ArtifactState::File {
                bytes: 6,
                digest: format!("sha256:{}", hex::encode(Sha256::digest(b"after!"))),
                permissions,
            }
        );
    }

    #[test]
    fn creation_and_deletion_are_recorded_as_absence() {
        let temp = tempfile::tempdir().expect("tempdir");
        let artifact = temp.path().join(".burin").join("new.json");

        record_mutation(
            temp.path(),
            intent("thing.create"),
            ArtifactPlan::Known(&[&artifact]),
            |_| {
                fs::create_dir_all(artifact.parent().expect("parent"))?;
                fs::write(&artifact, b"x").map_err(Into::into)
            },
        )
        .expect("create");
        record_mutation(
            temp.path(),
            intent("thing.delete"),
            ArtifactPlan::Known(&[&artifact]),
            |_| fs::remove_file(&artifact).map_err(Into::into),
        )
        .expect("delete");

        let receipts = read_ledger(&ledger_path(temp.path(), &artifact));
        assert_eq!(receipts.len(), 2);
        assert_eq!(receipts[0].artifacts[0].before, ArtifactState::Absent);
        assert!(matches!(
            receipts[0].artifacts[0].after,
            ArtifactState::File { .. }
        ));
        assert!(matches!(
            receipts[1].artifacts[0].before,
            ArtifactState::File { .. }
        ));
        assert_eq!(receipts[1].artifacts[0].after, ArtifactState::Absent);
        assert!(receipts.iter().all(|receipt| receipt.changed == Some(true)));
    }

    #[test]
    fn a_refused_mutation_is_still_recorded_and_its_error_is_returned() {
        let temp = tempfile::tempdir().expect("tempdir");
        let artifact = temp.path().join(".burin").join("locked.json");
        fs::create_dir_all(artifact.parent().expect("parent")).expect("mkdir");
        fs::write(&artifact, b"untouched").expect("seed");

        let error = record_mutation(
            temp.path(),
            intent("thing.update"),
            ArtifactPlan::Known(&[&artifact]),
            |_| Err::<(), _>(anyhow!("policy is managed")),
        )
        .expect_err("refused");

        assert!(error.to_string().contains("policy is managed"));
        let receipts = read_ledger(&ledger_path(temp.path(), &artifact));
        assert_eq!(receipts.len(), 1);
        assert_eq!(receipts[0].outcome, Outcome::Error);
        assert_eq!(receipts[0].changed, Some(false));
        assert_eq!(fs::read(&artifact).expect("read"), b"untouched");
    }

    #[test]
    fn the_ledger_lands_in_the_burin_root_that_owns_the_artifact() {
        let temp = tempfile::tempdir().expect("tempdir");
        let project = temp.path().join("project");
        let elsewhere = temp.path().join("home").join(".burin");

        assert_eq!(
            ledger_path(&project, &elsewhere.join("permission-policy.json")),
            elsewhere.join("receipts").join("mutations.ndjson")
        );
        assert_eq!(
            ledger_path(&project, &project.join(".burin/permission-policy.json")),
            project
                .join(".burin")
                .join("receipts")
                .join("mutations.ndjson")
        );
        // An artifact outside any `.burin` falls back to the scope root's.
        assert_eq!(
            ledger_path(&project, &project.join("src/main.rs")),
            project
                .join(".burin")
                .join("receipts")
                .join("mutations.ndjson")
        );
    }

    #[test]
    fn a_project_ledger_keeps_the_burin_dir_self_ignoring() {
        let temp = tempfile::tempdir().expect("tempdir");
        let artifact = temp.path().join("notes.txt");

        record_mutation(
            temp.path(),
            intent("thing.create"),
            ArtifactPlan::Known(&[&artifact]),
            |_| fs::write(&artifact, b"x").map_err(Into::into),
        )
        .expect("mutate");

        assert!(temp.path().join(".burin/.gitignore").is_file());
        assert!(temp
            .path()
            .join(".burin/receipts/mutations.ndjson")
            .is_file());
    }

    /// `~/.burin` is a `.burin` we were not given the project root for, and a
    /// `*` ignore marker there would ignore the user's own configuration.
    #[test]
    fn a_burin_dir_outside_the_scope_root_never_gets_an_ignore_marker() {
        let temp = tempfile::tempdir().expect("tempdir");
        let project = temp.path().join("project");
        let home_burin = temp.path().join("home").join(".burin");
        let artifact = home_burin.join("permission-policy.json");

        record_mutation(
            &project,
            intent("thing.create"),
            ArtifactPlan::Known(&[&artifact]),
            |_| {
                fs::create_dir_all(&home_burin)?;
                fs::write(&artifact, b"{}").map_err(Into::into)
            },
        )
        .expect("mutate");

        assert!(home_burin.join("receipts/mutations.ndjson").is_file());
        assert!(!home_burin.join(".gitignore").exists());
        assert!(!project.join(".burin").exists());
    }

    /// The distinction the mode field exists for: a delegated receipt must not
    /// look like a matched before/after pair an auditor can diff.
    #[test]
    fn a_delegated_receipt_says_so_and_claims_no_prior_observation() {
        let temp = tempfile::tempdir().expect("tempdir");
        let project = temp.path();
        let written = project.join("delegate-output.json");

        record_mutation(
            project,
            MutationIntent {
                subsystem: "sessions",
                action: "session.import",
                target_kind: "session-bundle",
                target_id: "/tmp/bundle.harnpack",
                scope: "project",
            },
            ArtifactPlan::Deferred,
            |discovered| {
                // Stand in for the delegate: it writes, then names the path.
                fs::write(&written, b"{\"imported\":true}")?;
                discovered.push(written.clone());
                Ok(())
            },
        )
        .expect("delegated mutation");

        let receipts = read_ledger(&ledger_path(
            project,
            &burin_dir::project_burin_dir(project),
        ));
        assert_eq!(receipts.len(), 1, "{receipts:?}");
        let receipt = &receipts[0];
        assert_eq!(receipt.mode, Mode::Delegated);
        assert_eq!(receipt.outcome, Outcome::Ok);
        // The after-state is a real digest of the file the delegate named.
        assert_eq!(
            receipt.artifacts[0].after,
            ArtifactState::File {
                bytes: 17,
                digest: format!(
                    "sha256:{}",
                    hex::encode(Sha256::digest(b"{\"imported\":true}"))
                ),
                permissions: ArtifactPermissions::read(
                    &fs::metadata(&written).unwrap().permissions()
                ),
            }
        );
        // The before-state is explicitly not an observation, and `changed` is
        // absent rather than guessed.
        assert!(!receipt.artifacts[0].before.is_observed());
        assert_eq!(receipt.changed, None);
        // The ledger records the canonical spelling on purpose, which on macOS
        // turns a `/var/folders` temp path into `/private/var/folders`. Compare
        // against the same normalization the ledger applies rather than the raw
        // path this test happened to build.
        assert_eq!(
            receipt.artifacts[0].path.as_deref(),
            Some(ledger_path_spelling(&written).as_str())
        );
    }

    /// A delegate that failed named nothing, and the receipt must not invent
    /// an artifact for a write that did not happen.
    #[test]
    fn a_failed_delegate_is_recorded_with_no_artifact() {
        let temp = tempfile::tempdir().expect("tempdir");
        let project = temp.path();

        let error = record_mutation(
            project,
            MutationIntent {
                subsystem: "sessions",
                action: "session.import",
                target_kind: "session-bundle",
                target_id: "/tmp/missing.harnpack",
                scope: "project",
            },
            ArtifactPlan::Deferred,
            |_| Err::<(), _>(anyhow!("failed to read session bundle")),
        )
        .expect_err("delegate failed");

        assert!(error.to_string().contains("failed to read session bundle"));
        let receipts = read_ledger(&ledger_path(
            project,
            &burin_dir::project_burin_dir(project),
        ));
        assert_eq!(receipts.len(), 1, "{receipts:?}");
        assert_eq!(receipts[0].mode, Mode::Delegated);
        assert_eq!(receipts[0].outcome, Outcome::Error);
        assert_eq!(receipts[0].artifacts[0].path, None);
        assert!(!receipts[0].artifacts[0].after.is_observed());
    }

    #[test]
    fn receipts_append_rather_than_replace() {
        let temp = tempfile::tempdir().expect("tempdir");
        let artifact = temp.path().join(".burin").join("thing.json");
        fs::create_dir_all(artifact.parent().expect("parent")).expect("mkdir");

        for index in 0..3 {
            record_mutation(
                temp.path(),
                intent("thing.update"),
                ArtifactPlan::Known(&[&artifact]),
                |_| fs::write(&artifact, format!("v{index}")).map_err(Into::into),
            )
            .expect("mutate");
        }

        let receipts = read_ledger(&ledger_path(temp.path(), &artifact));
        assert_eq!(receipts.len(), 3);
        assert!(matches!(
            receipts[2].artifacts[0].after,
            ArtifactState::File { bytes: 2, .. }
        ));
    }

    fn summarize(tokens: &[&str]) -> String {
        summarize_argv(tokens.iter().map(|token| (*token).to_string()))
    }

    #[test]
    fn partial_failure_keeps_every_planned_and_discovered_observation() {
        let root = tempfile::tempdir().unwrap();
        let overwritten = root.path().join("a.txt");
        let deleted = root.path().join("b.txt");
        let unchanged = root.path().join("c.txt");
        let discovered = root.path().join("safety.json");
        for path in [&overwritten, &deleted, &unchanged] {
            fs::write(path, b"before").unwrap();
        }
        let permissions =
            ArtifactPermissions::read(&fs::metadata(&overwritten).unwrap().permissions());
        let error = record_mutation(
            root.path(),
            intent("restore"),
            ArtifactPlan::Known(&[&overwritten, &deleted, &unchanged, &overwritten]),
            |reported| {
                fs::write(&overwritten, b"after")?;
                fs::remove_file(&deleted)?;
                fs::write(&discovered, b"safety")?;
                reported.push(discovered.clone());
                // Reporting a known path again cannot replace its measured before-state.
                reported.push(overwritten.clone());
                Err::<(), _>(anyhow!("synthetic-private-detail"))
            },
        )
        .unwrap_err();
        assert_eq!(error.to_string(), "synthetic-private-detail");
        let rows = read_ledger(&ledger_path(root.path(), &overwritten));
        assert_eq!(rows.len(), 1);
        let row = &rows[0];
        assert_eq!(row.artifacts.len(), 4);
        assert_eq!(row.mode, Mode::Mixed);
        assert_eq!(row.outcome, Outcome::Error);
        assert_eq!(row.changed, Some(true));
        let observation = |path: &Path| {
            row.artifacts
                .iter()
                .find(|artifact| {
                    artifact.path.as_deref() == Some(ledger_path_spelling(path).as_str())
                })
                .unwrap()
        };
        for path in [&overwritten, &deleted] {
            assert_eq!(
                observation(path).before,
                ArtifactState::File {
                    bytes: 6,
                    digest: format!("sha256:{}", hex::encode(Sha256::digest(b"before"))),
                    permissions: permissions.clone(),
                }
            );
            assert_eq!(observation(path).after, ArtifactState::read(path));
            assert_eq!(observation(path).changed, Some(true));
        }
        assert_eq!(observation(&deleted).after, ArtifactState::Absent);
        assert_eq!(observation(&unchanged).changed, Some(false));
        assert_eq!(observation(&discovered).mode, Mode::Delegated);
        assert!(!observation(&discovered).before.is_observed());
        assert_eq!(
            observation(&discovered).after,
            ArtifactState::read(&discovered)
        );
        assert_eq!(observation(&discovered).changed, None);
        assert!(!serde_json::to_string(row)
            .unwrap()
            .contains("synthetic-private-detail"));
    }

    #[test]
    fn an_unobserved_artifact_never_claims_a_measured_no_op() {
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().join("directory");
        fs::create_dir(&directory).unwrap();
        record_mutation(
            root.path(),
            intent("inspect"),
            ArtifactPlan::Known(&[&directory]),
            |_| Ok(()),
        )
        .unwrap();
        let rows = read_ledger(&ledger_path(root.path(), &directory));
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].artifacts.len(), 1);
        assert_eq!(rows[0].changed, None);
        assert_eq!(rows[0].artifacts[0].changed, None);
        assert!(!rows[0].artifacts[0].before.is_observed());
        assert!(!rows[0].artifacts[0].after.is_observed());
    }

    #[test]
    fn an_unwritable_ledger_blocks_the_effect_before_it_fires() {
        let temp = tempfile::tempdir().unwrap();
        let artifact = temp.path().join("source.txt");
        fs::write(&artifact, b"before").unwrap();
        let ledger = ledger_path(temp.path(), &artifact);
        fs::create_dir_all(&ledger).unwrap();
        let mut fired = false;
        let result = record_mutation(
            temp.path(),
            intent("replace"),
            ArtifactPlan::Known(&[&artifact]),
            |_| {
                fired = true;
                fs::write(&artifact, b"after")?;
                Ok(())
            },
        );
        assert!(result.is_err());
        assert!(!fired, "the effect ran without a writable receipt sink");
        assert_eq!(fs::read(&artifact).unwrap(), b"before");
    }

    #[test]
    fn different_owning_ledgers_are_refused_before_the_effect() {
        let temp = tempfile::tempdir().unwrap();
        let first = temp.path().join("one/.burin/policy.json");
        let second = temp.path().join("two/.burin/policy.json");
        let mut fired = false;
        let result = record_mutation(
            temp.path(),
            intent("replace"),
            ArtifactPlan::Known(&[&first, &second]),
            |_| {
                fired = true;
                Ok(())
            },
        );
        assert!(result
            .unwrap_err()
            .to_string()
            .contains("different owning ledgers"));
        assert!(!fired);
        assert_eq!(fs::read_dir(temp.path()).unwrap().count(), 0);
    }

    #[cfg(unix)]
    #[test]
    fn an_unrepresentable_filename_never_turns_into_an_absent_observation() {
        use std::os::unix::ffi::OsStringExt;
        let root = tempfile::tempdir().unwrap();
        let path = root
            .path()
            .join(std::ffi::OsString::from_vec(b"source-\xff".to_vec()));
        let created = fs::write(&path, b"real source");
        if let Err(error) = &created {
            // APFS and HFS+ refuse a name that is not valid UTF-8 with EILSEQ
            // (errno 92), so the file this test is about cannot exist on a Mac.
            // Accept that refusal on macOS only, and still prove the part that
            // does not need the file: a path that cannot be recorded is
            // refused before the effect. Any other platform or error fails.
            assert!(
                cfg!(target_os = "macos") && error.raw_os_error() == Some(92),
                "creating the non-UTF-8 fixture failed unexpectedly: {error}"
            );
            let mut fired = false;
            let result = record_mutation(
                root.path(),
                intent("replace"),
                ArtifactPlan::Known(&[&path]),
                |_| {
                    fired = true;
                    Ok(())
                },
            );
            assert!(result.unwrap_err().to_string().contains("valid UTF-8"));
            assert!(!fired);
            assert!(!root.path().join(".burin").exists());
            return;
        }
        let mut fired = false;
        let result = record_mutation(
            root.path(),
            intent("replace"),
            ArtifactPlan::Known(&[&path]),
            |_| {
                fired = true;
                fs::write(&path, b"replacement")?;
                Ok(())
            },
        );
        assert!(result.unwrap_err().to_string().contains("valid UTF-8"));
        assert!(!fired);
        assert_eq!(fs::read(&path).unwrap(), b"real source");
        assert!(!root.path().join(".burin").exists());

        record_mutation(
            root.path(),
            intent("delegate"),
            ArtifactPlan::Deferred,
            |paths| {
                paths.push(path.clone());
                Ok(())
            },
        )
        .unwrap();
        let rows = read_ledger(&ledger_path(root.path(), &path));
        assert_eq!(rows.len(), 1);
        let artifact = &rows[0].artifacts[0];
        assert!(artifact.path.is_none());
        assert!(!artifact.after.is_observed());
        assert_eq!(artifact.changed, None);
    }

    #[cfg(unix)]
    #[test]
    fn an_unrepresentable_link_target_is_explicitly_unknown() {
        use std::os::unix::ffi::OsStringExt;
        let root = tempfile::tempdir().unwrap();
        let link = root.path().join("link");
        std::os::unix::fs::symlink(std::ffi::OsString::from_vec(b"target-\xff".to_vec()), &link)
            .unwrap();
        assert!(!ArtifactState::read(&link).is_observed());
    }

    #[cfg(unix)]
    #[test]
    fn a_link_receipt_describes_the_link_without_reading_its_target() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let external = outside.path().join("outside.txt");
        fs::write(&external, b"outside content").unwrap();
        let link = root.path().join("link");
        std::os::unix::fs::symlink(&external, &link).unwrap();
        record_mutation(
            root.path(),
            intent("link.delete"),
            ArtifactPlan::Known(&[&link]),
            |_| fs::remove_file(&link).map_err(Into::into),
        )
        .unwrap();
        let rows = read_ledger(&ledger_path(root.path(), &link));
        assert_eq!(rows.len(), 1);
        assert_eq!(
            rows[0].artifacts[0].path.as_deref(),
            Some(ledger_path_spelling(&link).as_str())
        );
        assert_eq!(
            rows[0].artifacts[0].before,
            ArtifactState::Symlink {
                target: external.to_string_lossy().into_owned(),
            }
        );
        assert_eq!(rows[0].artifacts[0].after, ArtifactState::Absent);
        assert_eq!(fs::read(&external).unwrap(), b"outside content");
    }

    #[test]
    fn argv_summary_names_the_command_and_stops_before_caller_values() {
        // Two tokens name `<group> <action>`; everything after is caller data,
        // and on a credential subcommand that data can be a secret.
        assert_eq!(
            summarize(&["approvals", "revoke", "allow-a728d03b"]),
            "approvals revoke"
        );
        assert_eq!(
            summarize(&["keys", "set", "anthropic", "sk-live-x"]),
            "keys set"
        );
        assert_eq!(summarize(&["--project", "/tmp/x", "approvals"]), "");
        assert_eq!(summarize(&[]), "");
    }

    /// Two subsystems handing the ledger two spellings of one location must
    /// produce one recorded path. Measured on 2026-08-17: `permissions add`
    /// recorded `/var/folders/.../permission.json` while `env lifecycle init`
    /// recorded `/private/var/folders/.../worktree-lifecycle.toml` in the same
    /// sandbox, so a path grep over the ledger found one and missed the other.
    #[test]
    fn one_location_gets_one_spelling_however_the_caller_spelled_it() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        let existing = root.join("already-there.json");
        std::fs::write(&existing, b"{}").expect("write");

        // The symlinked and resolved spellings of the same file agree.
        let resolved_root = root.canonicalize().expect("canonicalize root");
        assert_eq!(
            ledger_path_spelling(&existing),
            ledger_path_spelling(&resolved_root.join("already-there.json")),
            "the same existing file recorded under two spellings"
        );

        // A file that does not exist yet is the normal case — the before-state
        // of a creation — and still resolves through its existing parent.
        let pending = root.join("nested").join("not-yet.toml");
        std::fs::create_dir_all(pending.parent().expect("parent")).expect("mkdir");
        assert_eq!(
            ledger_path_spelling(&pending),
            resolved_root
                .join("nested")
                .join("not-yet.toml")
                .to_string_lossy(),
            "a not-yet-created artifact lost its resolved parent"
        );

        // Nothing on the path exists: recorded as given rather than refused.
        let unresolvable = root.join("no").join("such").join("tree.json");
        assert!(ledger_path_spelling(&unresolvable).ends_with("tree.json"));
    }
}
