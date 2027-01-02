//! The behavioral half of #6472 step 4: what each subcommand *actually* writes,
//! measured, against what its coverage row claims.
//!
//! [`burin_tui_headless::mutation_coverage`] owns the completeness ratchet —
//! every subcommand has a row, and every row is a decision. That check is cheap
//! and it is also blind: it proves someone wrote down an answer, not that the
//! answer is true. A row could claim `read-only` for a subcommand that quietly
//! rewrites a config file and nothing would notice.
//!
//! This test closes that gap by measuring instead of reading. Each exercised
//! case runs the real `burin headless` binary in its own sandbox under a full
//! before/after file inventory (path, length, and SHA-256 of every file), and
//! the measured delta must match the row:
//!
//! - `records` — the run changed something durable, wrote a receipt, and every
//!   receipt claiming a change names a path that really changed.
//! - `read-only` — the run changed nothing at all and wrote no receipt.
//!
//! Both directions matter. Asserting only that mutations get receipts would
//! pass a build that receipts everything including reads, which is how the
//! original defect's mirror image gets introduced: #6472's own slice-1 review
//! caught a workspace-trust write landing inside a read-only command's
//! recorded region. And asserting only that reads stay clean would pass a
//! build that records nothing.

#![cfg(unix)]

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use burin_tui_headless::mutation_coverage::{
    exemption_report, exercised, rows, CoverageCase, CoverageFixture, Expectation,
};
use burin_tui_util::test_dir::TestDir;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

mod common;

/// Relative paths whose churn is not a durable mutation — scratch that a run
/// legitimately touches without changing the user's state.
///
/// Measured empty on 2026-08-17: every exercised case's delta was either
/// exactly the artifacts it claims to write, or nothing. Nothing churns, so
/// nothing is excluded, and [`the_check_looks_at_every_path`] holds it there —
/// an empty allowlist is the strongest form this check can take, and it is
/// already the terminal state of a shrink-only ratchet.
const SCRATCH_PREFIXES: &[&str] = &[];

/// Exemptions are debt. This number only moves down.
///
/// Set to the count measured when step 4 landed. Enrolling an exempt
/// subcommand means lowering it; a new subcommand that arrives exempt has to
/// raise it, which is a visible, arguable line in a diff rather than a quiet
/// addition to a list nobody reads. Raised to 35 for `sandbox` (bc#7534),
/// whose only delta is the Harn toolchain cache every confined child gets.
/// Raised to 36 for `memory`, measured like `learn`: even `memory list` leaves
/// Harn runtime bootstrap under `.harn/`. Back to 35 without `repo-hud`.
const EXEMPT_BASELINE: usize = 35;

/// The ledger filename, from `burin_tui_util::mutation_receipt`. Matched by
/// name anywhere under the sandbox rather than at one predicted location, so a
/// receipt written somewhere unexpected is found rather than missed.
const LEDGER_FILE: &str = "mutations.ndjson";

/// One file's identity: permissions, length, and content digest. Length alone would miss a
/// same-size rewrite, which is exactly what editing a rule inside a JSON
/// document looks like.
type Inventory = BTreeMap<PathBuf, String>;

fn inventory(root: &Path) -> Inventory {
    let mut out = Inventory::new();
    collect(root, root, &mut out);
    out
}

fn collect(root: &Path, dir: &Path, out: &mut Inventory) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        // `symlink_metadata` so a link is inventoried as itself. Following it
        // could walk out of the sandbox, and could double-count a target.
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.is_dir() {
            collect(root, &path, out);
        } else {
            let relative = path.strip_prefix(root).unwrap_or(&path).to_path_buf();
            let identity = if meta.is_symlink() {
                format!(
                    "symlink:{:?}",
                    fs::read_link(&path).expect("read inventory link")
                )
            } else {
                match fs::read(&path) {
                    Ok(bytes) => format!(
                        "{}:{}:{}",
                        bytes.len(),
                        hex::encode(Sha256::digest(&bytes)),
                        common::file_permissions(&meta.permissions()),
                    ),
                    // Unreadable is still a state, and a change in it is still a
                    // change. Recording the error keeps it in the diff instead of
                    // silently dropping the file from both sides.
                    Err(error) => format!("unreadable:{}", error.kind()),
                }
            };
            out.insert(relative, identity);
        }
    }
}

/// Every relative path that appeared, vanished, or changed content.
fn delta(before: &Inventory, after: &Inventory) -> BTreeSet<PathBuf> {
    let mut changed = BTreeSet::new();
    for (path, identity) in after {
        if before.get(path) != Some(identity) {
            changed.insert(path.clone());
        }
    }
    for path in before.keys() {
        if !after.contains_key(path) {
            changed.insert(path.clone());
        }
    }
    changed
        .into_iter()
        .filter(|path| !is_scratch(path))
        .collect()
}

fn is_scratch(path: &Path) -> bool {
    let text = path.to_string_lossy();
    SCRATCH_PREFIXES
        .iter()
        .any(|prefix| text.starts_with(prefix))
}

/// The receipt spine's own files, which every recorded mutation necessarily
/// touches. They are real writes, but a run whose *only* delta is the ledger
/// and its ignore marker has recorded a mutation it did not make, so they are
/// excluded when asking "did this change any durable state".
fn is_receipt_infrastructure(path: &Path) -> bool {
    let text = path.to_string_lossy();
    text.ends_with(LEDGER_FILE) || text.ends_with(".burin/.gitignore")
}

/// Receipt lines under `root`, across every ledger in the sandbox.
fn receipts(root: &Path) -> Vec<Value> {
    let mut found = Vec::new();
    for path in inventory(root).keys() {
        if !path.to_string_lossy().ends_with(LEDGER_FILE) {
            continue;
        }
        let Ok(text) = fs::read_to_string(root.join(path)) else {
            continue;
        };
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            found.push(
                serde_json::from_str(line)
                    .unwrap_or_else(|error| panic!("receipt line is not JSON: {error}\n{line}")),
            );
        }
    }
    found
}

fn sha256_hex(input: &[u8]) -> String {
    hex::encode(Sha256::digest(input))
}

/// A sandbox project, trusted so policy writes are permitted.
fn sandbox(label: &str) -> TestDir {
    let base = TestDir::new(&format!("burin-mutation-coverage-{label}-"));
    let home = base.join("home");
    fs::create_dir_all(&home).expect("mkdir home");

    let normalized = fs::canonicalize(&base)
        .unwrap_or_else(|_| base.to_path_buf())
        .to_string_lossy()
        .into_owned();
    let trust = json!({
        "version": 1,
        "entries": [{
            "id": format!("sha256:{}", sha256_hex(normalized.as_bytes())),
            "path": normalized,
            "trustLevel": "trusted",
            "createdAt": "2026-01-01T00:00:00.000Z",
            "updatedAt": "2026-01-01T00:00:00.000Z",
        }],
    });
    fs::write(
        home.join("workspace-trust.json"),
        serde_json::to_string(&trust).expect("serialize trust"),
    )
    .expect("write trust");

    // `run` gives every command a hermetic Burin home, and that home sits
    // inside the project. Provisioning it here keeps it out of the measurement:
    // otherwise the first command in each case appears to have written a trust
    // ledger it never touched.
    common::provision_hermetic_burin_home(&base);
    base
}

struct Run {
    code: i32,
    stdout: String,
    stderr: String,
}

fn run(project: &Path, argv: &[String]) -> Run {
    let home = project.join("home");
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(argv)
        .env("BURIN_TESTING", "1")
        .env(
            "BURIN_PERMISSION_POLICY_USER_PATH",
            home.join("permission.json"),
        )
        .env(
            "BURIN_WORKSPACE_TRUST_PATH",
            home.join("workspace-trust.json"),
        )
        .stdin(std::process::Stdio::null());
    common::with_hermetic_burin_home(&mut command, project);
    common::with_hermetic_harn_roots(&mut command, project);

    let output = command.output().expect("run burin headless");
    Run {
        code: output.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    }
}

fn fixture_command(project: &Path, case: &CoverageCase) -> (Vec<String>, Vec<PathBuf>) {
    match case.fixture {
        None => (case.argv.clone(), Vec::new()),
        Some(CoverageFixture::CheckpointRevert) => {
            let source = project.join("source.txt");
            let added = project.join("added.txt");
            fs::write(&source, b"checkpoint bytes").unwrap();
            let created = run(project, &["checkpoint".into(), "create".into()]);
            assert_eq!(created.code, 0, "{}", created.stderr);
            let created: Value = serde_json::from_str(&created.stdout).unwrap();
            let id = created["checkpoint"]["id"].as_str().unwrap();
            fs::write(&source, b"overwritten bytes").unwrap();
            fs::write(&added, b"new file to delete").unwrap();
            let preview = run(project, &["checkpoint".into(), "revert".into(), id.into()]);
            assert_eq!(preview.code, 0, "{}", preview.stderr);
            let preview: Value = serde_json::from_str(&preview.stdout).unwrap();
            assert_eq!(preview["status"], "preview");
            let tree = preview["observed_tree"].as_str().unwrap();
            (
                vec![
                    "checkpoint".into(),
                    "revert".into(),
                    id.into(),
                    "--confirm".into(),
                    "--expect-tree".into(),
                    tree.into(),
                ],
                vec![source, added],
            )
        }
    }
}

/// The measurement, per exercised case.
#[test]
fn every_exercised_case_writes_what_its_row_claims() {
    let _git = burin_tui_util::test_env::isolated_git();
    println!("{}", exemption_report());

    for row in exercised() {
        for (index, case) in row.cases.iter().enumerate() {
            let label = format!("{} case {index} ({})", row.name, case.argv.join(" "));
            let project = sandbox(&format!("{}-{index}", row.name));

            if case.setup_git {
                for args in [
                    vec!["init", "-q"],
                    vec![
                        "-c",
                        "user.name=Fixture",
                        "-c",
                        "user.email=fixture@example.invalid",
                        "-c",
                        "commit.gpgsign=false",
                        "commit",
                        "--allow-empty",
                        "-qm",
                        "fixture",
                    ],
                ] {
                    let output = Command::new("git")
                        .current_dir(&project)
                        .args(args)
                        .output()
                        .unwrap();
                    assert!(
                        output.status.success(),
                        "{label}: Git fixture failed: {}",
                        String::from_utf8_lossy(&output.stderr)
                    );
                }
            }

            for setup in &case.setup {
                let result = run(&project, setup);
                assert_eq!(
                    result.code,
                    0,
                    "{label}: setup `{}` exited {}\nstdout: {}\nstderr: {}",
                    setup.join(" "),
                    result.code,
                    result.stdout,
                    result.stderr
                );
            }

            let (argv, expected_source_paths) = fixture_command(&project, case);
            let before_files = inventory(&project);
            let before_receipts = receipts(&project).len();
            let result = run(&project, &argv);
            let after_files = inventory(&project);
            let all_receipts = receipts(&project);

            assert_eq!(
                result.code, 0,
                "{label}: exited {}\nstdout: {}\nstderr: {}",
                result.code, result.stdout, result.stderr
            );

            let touched = delta(&before_files, &after_files);
            let new_receipts = &all_receipts[before_receipts.min(all_receipts.len())..];
            let substantive: BTreeSet<&PathBuf> = touched
                .iter()
                .filter(|path| !is_receipt_infrastructure(path))
                .collect();

            match case.expect {
                Expectation::ReadOnly => {
                    assert!(
                        touched.is_empty(),
                        "{label} is declared read-only but changed {touched:?}. Either the row \
                         is wrong, or a read-only command is writing durable state — the second \
                         is the mirror image of #6472 and the more likely one."
                    );
                    assert!(
                        new_receipts.is_empty(),
                        "{label} is declared read-only but wrote {} receipt(s). A receipt for a \
                         mutation that did not happen makes the ledger lie in the other \
                         direction.",
                        new_receipts.len()
                    );
                }
                Expectation::Records => {
                    assert!(
                        !substantive.is_empty(),
                        "{label} is declared to record a mutation but changed nothing durable \
                         (delta: {touched:?}). The case no longer exercises the write it was \
                         written for, so it is measuring nothing."
                    );
                    assert!(
                        !new_receipts.is_empty(),
                        "{label} mutated {substantive:?} and left no receipt. This is #6472 \
                         exactly: an audit-relevant mutation with no recorded trace."
                    );
                    assert_receipts_name_real_changes(&label, new_receipts, &project, &substantive);
                    let observed: BTreeSet<PathBuf> = new_receipts
                        .iter()
                        .flat_map(|receipt| {
                            receipt["artifacts"].as_array().expect("artifact census")
                        })
                        .filter(|artifact| {
                            artifact["mode"] == "attested" && artifact["changed"] == true
                        })
                        .map(|artifact| {
                            PathBuf::from(artifact["path"].as_str().expect("observed path"))
                        })
                        .collect();
                    let root = project.canonicalize().unwrap();
                    for source in expected_source_paths {
                        let source = root.join(source.strip_prefix(&project).unwrap());
                        assert!(observed.contains(&source),
                            "{label}: changed source {} has no attested receipt; observed {observed:?}",
                            source.display());
                    }
                }
            }

            fs::remove_dir_all(&project).ok();
        }
    }
}

/// A receipt that claims a change must name a path that really changed.
///
/// This is the assertion that makes the ledger evidence rather than narration.
/// Without it a subsystem could record a plausible-looking path it never wrote
/// — the receipt-drift failure the closure bracketing exists to prevent — and
/// every other check here would still pass.
fn assert_receipts_name_real_changes(
    label: &str,
    new_receipts: &[Value],
    project: &Path,
    substantive: &BTreeSet<&PathBuf>,
) {
    // Compare resolved absolute paths: the sandbox lives under a symlinked
    // temp root on macOS, so the recorded spelling and the walked spelling
    // are both canonicalized before they are matched.
    let resolved_root = fs::canonicalize(project).unwrap_or_else(|_| project.to_path_buf());
    let changed_paths: BTreeSet<PathBuf> = substantive
        .iter()
        .map(|relative| resolved_root.join(relative))
        .collect();

    let mut named_a_change = false;
    for receipt in new_receipts {
        let artifacts = receipt["artifacts"]
            .as_array()
            .expect("receipt artifact census");
        assert!(
            !artifacts.is_empty(),
            "{label}: receipt has no observations"
        );
        for artifact in artifacts {
            let Some(recorded) = artifact["path"].as_str() else {
                continue;
            };
            let recorded = PathBuf::from(recorded);
            let names_a_change = changed_paths.contains(&recorded);
            named_a_change |= names_a_change;

            if artifact["changed"] == json!(true) {
                assert!(
                    names_a_change,
                    "{label}: a receipt says it changed {} but that path did not change. Measured \
                     changes: {changed_paths:?}",
                    recorded.display()
                );
            }
        }
    }

    assert!(
        named_a_change,
        "{label}: {} receipt(s) were written and none names a path that changed ({changed_paths:?}). \
         The ledger recorded the mutation somewhere other than where it happened.",
        new_receipts.len()
    );
}

/// Proof the instrument can see. A measurement that cannot detect a write it
/// was handed directly would report every case clean, and the whole suite
/// above would be vacuously green.
#[test]
fn the_inventory_detects_a_write_a_rename_and_a_deletion() {
    let project = sandbox("selftest");
    fs::write(project.join("kept.txt"), b"same").expect("write kept");
    fs::write(project.join("edited.txt"), b"before").expect("write edited");
    fs::write(project.join("removed.txt"), b"gone soon").expect("write removed");

    let before = inventory(&project);

    fs::write(project.join("added.txt"), b"new").expect("write added");
    // Same length, different bytes: a digest catches it, a size check does not.
    fs::write(project.join("edited.txt"), b"After!").expect("rewrite edited");
    fs::remove_file(project.join("removed.txt")).expect("remove");

    let touched = delta(&before, &inventory(&project));
    assert_eq!(
        touched,
        [
            PathBuf::from("added.txt"),
            PathBuf::from("edited.txt"),
            PathBuf::from("removed.txt"),
        ]
        .into_iter()
        .collect::<BTreeSet<_>>(),
        "the inventory missed a change it was handed directly"
    );
    assert!(
        !touched.contains(&PathBuf::from("kept.txt")),
        "the inventory reported an untouched file as changed"
    );

    fs::remove_dir_all(&project).ok();
}

/// Every path in the sandbox is inspected, and it stays that way.
///
/// An allowlist entry is a place this check has agreed to stop looking, which
/// is where a real unrecorded mutation would eventually hide. The list is
/// empty because the measurement found nothing that needs excluding. Adding
/// the first entry means editing this assertion, which puts the decision in a
/// diff someone has to argue for rather than in a list that quietly grows.
#[test]
fn the_check_looks_at_every_path() {
    assert!(
        SCRATCH_PREFIXES.is_empty(),
        "the scratch allowlist is no longer empty: {SCRATCH_PREFIXES:?}. If a run produces \
         unavoidable churn, prefer making the run not produce it; if it must be excluded, \
         replace this with a numeric baseline that only moves down."
    );
}

/// Exemptions only shrink too, so the unmeasured set cannot quietly grow.
#[test]
fn the_exemption_list_only_shrinks() {
    let exempt = rows().into_iter().filter(|row| row.is_exempt()).count();
    assert!(
        exempt <= EXEMPT_BASELINE,
        "{exempt} subcommands are exempt from mutation-coverage measurement, up from the \
         {EXEMPT_BASELINE} baseline. A new subcommand may not arrive already exempt without \
         raising this number deliberately.\n\n{}",
        exemption_report()
    );
}
