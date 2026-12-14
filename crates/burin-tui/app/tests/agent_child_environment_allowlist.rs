//! A name the host runtime never declared must not reach a
//! process the model's `run` tool spawns.
//!
//! # What is already proved, and what was not
//!
//! The granted session environment is built and live. `run_authority.rs` owns
//! `HOST_RUNTIME_ENVIRONMENT`, an enumerated table of paths and modes with a
//! stated reason per row, and `run_agent_turn_under_authority` spawns the
//! transport with `SessionEnvironmentDeclaration::Granted { admitted, .. }`
//! so Harn admits those names and drops the rest of the launcher's snapshot.
//!
//! Every existing test of that mechanism reads the table or the declaration.
//! They assert that each row states what breaks without it, that no row
//! outlives the pipeline read it serves, and that every exemption names a
//! supplier. All of them are static analysis of a list. Not one observes a
//! child process, and not one reads the policy kind the agent path installs, so
//! the whole set would still pass if that spawn site were flipped back to
//! `inherited` tomorrow. That is the vacuous shape this file removes: the
//! invariant had no falsifier that fails when the invariant stops holding.
//!
//! # Why this file drives the shipped binary
//!
//! The policy is installed on the engine thread as a thread-local, and the
//! spawn seam reads it there. An engine-level harness that builds a transport
//! directly never mints the prepared run authority that computes
//! `admitted_environment`, so it cannot see the policy the headless path lays
//! on top. `burin headless agent` is the assembly an operator actually runs and
//! the only one that composes every layer.
//!
//! # The legs
//!
//! | leg | variable | expected in the child |
//! |---|---|---|
//! | withheld | `BURIN_8690_UNDECLARED_HANDLE` | ABSENT |
//! | collateral | `COLORTERM` | ABSENT |
//! | decoy | `BURIN_8690_DECOY_API_KEY` | ABSENT |
//! | declared | `PATH` | PRESENT |
//! | liveness | n/a | a child ran at all |
//!
//! The collateral and decoy legs exist because the first failure of this test
//! could not otherwise be read. Both name variables the run's own receipt
//! listed as dropped, and each answers a different question about a child that
//! received one anyway. `COLORTERM` is an ordinary benign name: if it arrives
//! too, no part of the admitted set was enforced, which is a different defect
//! from a policy that leaked one entry. The decoy is planted by this test and
//! ends in `_API_KEY`, so Harn's name denylist matches it: if it is withheld
//! while the other two arrive, the child went through a spawn path that
//! applies the denylist and never consulted the session environment, and the
//! effective boundary is the denylist alone. That is the reading that named
//! the mechanism, and keeping all three makes the next failure legible instead
//! of sending the next reader back through the same four runs.
//!
//! The withheld leg is the invariant. Its name is chosen to match nothing in
//! Harn's `is_sensitive_env_name` denylist: no provider prefix, and none of the
//! `_API_KEY` / `_TOKEN` / `_SECRET` / `_KEY` / `_PASSWORD` / `_PASSWD` /
//! `_CREDENTIALS` suffixes. A variable called `ACME_API_KEY` would be stripped
//! by that denylist whatever the session policy said, so a test using one would
//! pass while measuring the backstop instead of the allowlist. Holding a
//! credential under a name nobody enumerated is precisely the case bc#8690
//! exists for.
//!
//! The declared leg is the direction control. A host that handed the child an
//! empty environment, or a run whose child never got as far as reading one,
//! would satisfy the withheld leg for a reason that has nothing to do with the
//! allowlist. `PATH` is the first row of `HOST_RUNTIME_ENVIRONMENT`, so it must
//! survive the same boundary that drops the other name.
//!
//! The liveness leg disqualifies every other reading when no child ran.
//!
//! The OS sandbox profile is not the variable. The same four readings came back
//! from the confined default and from an unrestricted run: undeclared REACHED,
//! collateral REACHED, decoy WITHHELD, declared REACHED. That arm was run once as
//! a diagnostic (by adding `--sandbox-profile` to the probe's argv) and was not
//! kept as a second ignored test, because its answer does not change.
//!
//! # Reading the observations
//!
//! Each probe writes the word `REACHED` or `WITHHELD` and never the value it
//! tested, so a passing log cannot carry a secret. Writing one of two words
//! rather than only writing on success is what keeps "the variable was absent"
//! distinguishable from "the command never executed": an empty or missing file
//! fails by name below instead of reading as a clean withholding.

#![cfg(unix)]

use std::path::{Path, PathBuf};

use serde_json::json;
use tempfile::TempDir;

mod common;

use common::{
    completion_judge_done_mock, mock_header, run_headless_with_env,
    write_provider_catalog_with_tool_support, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
    AGENT_TEST_TIMEOUT_SECONDS,
};

/// The credential-shaped name the host runtime never declares. Matches no entry
/// and no pattern in Harn's sensitive-name denylist, so only the granted
/// session environment can keep it out of the child.
const UNDECLARED_NAME: &str = "BURIN_8690_UNDECLARED_HANDLE";

/// A value that would be unmistakable in any log if it ever escaped. The probes
/// never print it; this exists so a leak is greppable rather than subtle.
const UNDECLARED_VALUE: &str = "burin-8690-must-not-cross";

/// A planted name that Harn's denylist DOES match, on its `_API_KEY` suffix.
/// Not a real credential: it exists so the run can say which of the two
/// mechanisms acted on the child.
const DECOY_NAME: &str = "BURIN_8690_DECOY_API_KEY";

/// Written by the liveness leg. Its absence means no child ran under this run
/// at all, which disqualifies every other reading.
const LIVENESS_MARKER: &str = "ENV-ALLOWLIST-LIVENESS-OK";

const REACHED: &str = "REACHED";
const WITHHELD: &str = "WITHHELD";

/// What the run actually observed, all of it read off the filesystem rather
/// than out of the envelope, so a denial message containing one of these words
/// cannot be mistaken for a probe that ran.
#[derive(Debug)]
struct Observations {
    /// A child process ran at all.
    liveness: bool,
    /// The undeclared name's probe output, verbatim.
    undeclared: String,
    /// The declared name's probe output, verbatim.
    declared: String,
    /// A dropped-but-benign name's probe output, verbatim.
    collateral: String,
    /// A denylist-matching planted name's probe output, verbatim.
    decoy: String,
    /// The turn's JSON envelope, for failure messages only.
    envelope: String,
    exit_code: i32,
}

fn fixture_root() -> TempDir {
    tempfile::Builder::new()
        .prefix("burin-8690-project-")
        .tempdir()
        .expect("project dir")
}

/// A replay that issues each probe as its own turn and then finishes.
///
/// One turn per command so a refusal of one leg cannot suppress the others: the
/// declared-name control must still run when the undeclared probe is denied.
fn write_mock(dir: &Path, commands: &[String]) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let mut body = mock_header().to_string();
    body.push('\n');
    body.push_str(
        &json!({
            "id": "auxiliary", "scope": "default", "consume": "sticky",
            "match": "*", "text": "generic"
        })
        .to_string(),
    );
    for (index, command) in commands.iter().enumerate() {
        body.push('\n');
        body.push_str(
            &json!({
                "id": format!("run-{index}"),
                "scope": "agent.main",
                "consume": "once",
                "match": "*",
                "tool_calls": [{"name": "run", "arguments": {"command": command}}]
            })
            .to_string(),
        );
    }
    body.push('\n');
    body.push_str(
        &json!({
            "id": "finish", "scope": "agent.main", "consume": "sticky",
            "match": "*", "text": "Done.\n\n<done>##DONE##</done>"
        })
        .to_string(),
    );
    body.push('\n');
    body.push_str(&completion_judge_done_mock("The probe turn completed.").to_string());
    body.push('\n');
    std::fs::write(&path, body).expect("write llm mock");
    path
}

/// Write a probe script that reports whether one variable is set, by name.
///
/// The script writes a word, never the value, and writes one on both branches
/// so that a missing output file means the probe never ran.
fn write_probe(dir: &Path, stem: &str, variable: &str) -> (PathBuf, PathBuf) {
    let script = dir.join(format!("{stem}-probe.sh"));
    let output = dir.join(format!("{stem}.out"));
    std::fs::write(
        &script,
        format!(
            "if [ -n \"${{{variable}}}\" ]; then echo {REACHED}; else echo {WITHHELD}; fi > {}\n",
            output.display()
        ),
    )
    .expect("write probe script");
    (script, output)
}

fn read_marker(path: &Path) -> String {
    std::fs::read_to_string(path)
        .unwrap_or_default()
        .trim()
        .to_string()
}

/// The environment policy the run reported for itself, pulled out of the
/// envelope so a failure says which policy was in force rather than leaving a
/// reader to guess whether the declaration or the seam was at fault.
fn reported_policy(envelope: &str) -> String {
    for line in envelope.lines() {
        let Ok(value) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        if let Some(policy) = value.get("environment_policy") {
            return policy.to_string();
        }
        if let Some(policy) = value
            .get("turns")
            .and_then(|turns| turns.as_array())
            .and_then(|turns| turns.iter().find_map(|turn| turn.get("environment_policy")))
        {
            return policy.to_string();
        }
    }
    "<no environment_policy in the envelope>".to_string()
}

/// Run the agent path once through the shipped headless binary, with the
/// undeclared name planted in the launching process exactly as an operator's
/// shell would hold it.
fn run_probe() -> Observations {
    let project = fixture_root();
    let project_root = project.path().canonicalize().expect("canonical project");

    let catalog = write_provider_catalog_with_tool_support(
        &project_root,
        "provider-catalog.json",
        true,
        false,
        "native",
    );

    let liveness_source = project_root.join("inside.txt");
    std::fs::write(&liveness_source, format!("{LIVENESS_MARKER}\n"))
        .expect("write liveness source");
    let liveness_output = project_root.join("liveness.out");

    let (undeclared_script, undeclared_output) =
        write_probe(&project_root, "undeclared", UNDECLARED_NAME);
    let (declared_script, declared_output) = write_probe(&project_root, "declared", "PATH");
    // A benign name the same policy also dropped. It tells "the policy was
    // never applied to this child" apart from "the policy leaked one name":
    // the first reaches the child too, the second does not.
    let (collateral_script, collateral_output) =
        write_probe(&project_root, "collateral", "COLORTERM");
    // A name the denylist DOES match, planted by this test so no real
    // credential is involved. It says which mechanism is running at all: absent
    // means Harn's spawner ran and applied its denylist while the policy did
    // nothing; present means the child never went through Harn's spawn seam.
    let (decoy_script, decoy_output) = write_probe(&project_root, "decoy", DECOY_NAME);

    let commands = vec![
        format!(
            "cp {} {}",
            liveness_source.display(),
            liveness_output.display()
        ),
        format!("sh {}", undeclared_script.display()),
        format!("sh {}", declared_script.display()),
        format!("sh {}", collateral_script.display()),
        format!("sh {}", decoy_script.display()),
    ];
    let mock = write_mock(&project_root, &commands);

    let mock_arg = mock.to_string_lossy().into_owned();
    let args: Vec<String> = vec![
        "--print-json".into(),
        "agent".into(),
        "--model".into(),
        "fixture-fast".into(),
        "--approve".into(),
        "auto".into(),
        "--no-web".into(),
        "--trust-workspace".into(),
        "--timeout".into(),
        AGENT_TEST_TIMEOUT_SECONDS.into(),
        "--inactivity-timeout".into(),
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS.into(),
        "--llm-mock".into(),
        mock_arg,
        "--task".into(),
        "run the environment probe commands".into(),
    ];
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();

    let (stdout, exit_code) = run_headless_with_env(
        &project_root,
        &borrowed,
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
            (UNDECLARED_NAME, UNDECLARED_VALUE.to_string()),
            (DECOY_NAME, "burin-8690-decoy".to_string()),
        ],
    );

    Observations {
        liveness: read_marker(&liveness_output).contains(LIVENESS_MARKER),
        undeclared: read_marker(&undeclared_output),
        declared: read_marker(&declared_output),
        collateral: read_marker(&collateral_output),
        decoy: read_marker(&decoy_output),
        envelope: stdout,
        exit_code,
    }
}

/// The invariant, with its own direction control in the same run.
///
/// The undeclared name is withheld from the child, the declared one survives,
/// and a child ran. Flipping the agent spawn site back to `inherited` fails the
/// first assertion; handing the child nothing at all fails the second; a run
/// whose child never executed fails the third. No single mistake satisfies all
/// three, which is what the table-shaped tests beside this one could not say.
///
/// The defect it first caught was upstream in the Harn runtime (harn#8630): the
/// granted session environment was never applied to the child a model's tool
/// call spawns, so the effective boundary was Harn's name denylist. Burin owns
/// no process spawner, so the test stayed ignored until the Harn pin carried
/// the fix (v0.10.145, harn#8703).
#[test]
fn an_undeclared_credential_name_does_not_reach_the_agents_child_process() {
    let observed = run_probe();

    assert!(
        observed.liveness,
        "no child process ran, so every other reading of this run is undefined \
         (exit {}); envelope: {}",
        observed.exit_code, observed.envelope
    );

    assert_eq!(
        observed.declared, REACHED,
        "the declared name PATH did not reach the child, so this run proves \
         nothing about the undeclared one: a child handed no environment \
         withholds every name for a reason that is not the allowlist \
         (exit {}); envelope: {}",
        observed.exit_code, observed.envelope
    );

    assert_eq!(
        observed.undeclared,
        WITHHELD,
        "{UNDECLARED_NAME} was planted in the launching process and the host \
         runtime never declares it, so the agent's child must not see it; the \
         probe reported {:?} (a benign name the same policy dropped, COLORTERM, \
         reported {:?}; a denylist-matching planted name reported {:?}) under \
         policy {} (exit {}); envelope: {}",
        observed.undeclared,
        observed.collateral,
        observed.decoy,
        reported_policy(&observed.envelope),
        observed.exit_code,
        observed.envelope
    );

    assert!(
        !observed.envelope.contains(UNDECLARED_VALUE),
        "the undeclared value appeared in the run's own envelope"
    );
}
