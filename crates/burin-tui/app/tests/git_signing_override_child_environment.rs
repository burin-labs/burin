//! An operator's per-process git signing override reaches the
//! agent's git, and a block that also carries a non-signing key does not.
//!
//! Git reads `GIT_CONFIG_COUNT` plus numbered `GIT_CONFIG_KEY_i` /
//! `GIT_CONFIG_VALUE_i` pairs from its environment. Under the granted session
//! policy those names were dropped, so a run without an SSH agent could not
//! sign even when the operator pointed git at a key file for that process.
//!
//! This drives `burin headless agent`, the assembly an operator runs, because
//! the policy is composed from the prepared run's declaration and applied at
//! Harn's spawn seam; nothing narrower holds both. The child runs `git config
//! --get user.signingkey`, so the reading is git's own answer, not a name check.
//!
//! The withheld run is the negative control: the same signing pair, plus an
//! `http.extraheader` pair, must reach the child as nothing at all, and the run
//! record must name the key that kept the block out.

#![cfg(unix)]

use std::path::Path;

use serde_json::{json, Value};

mod common;

use common::{
    completion_judge_done_mock, mock_header, run_headless_with_env,
    write_provider_catalog_with_tool_support, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
    AGENT_TEST_TIMEOUT_SECONDS,
};

const SIGNING_KEY_PATH: &str = "/nonexistent/burin-9809/id_ed25519";
const HEADER_VALUE: &str = "AUTHORIZATION: basic burin-9809-must-not-cross";

struct Run {
    /// `git config --get user.signingkey` as the agent's child saw it, or
    /// `UNSET` when git found nothing. Missing means the probe never ran.
    signing_key: Option<String>,
    /// Whether any `GIT_CONFIG_*` name reached the child.
    any_config_name: Option<String>,
    policy: Value,
    envelope: String,
    exit_code: i32,
}

fn write_mock(dir: &Path, command: &str) -> std::path::PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let lines = [
        mock_header().to_string(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky",
               "match": "*", "text": "generic"})
        .to_string(),
        json!({"id": "probe", "scope": "agent.main", "consume": "once", "match": "*",
               "tool_calls": [{"name": "run", "arguments": {"command": command}}]})
        .to_string(),
        json!({"id": "finish", "scope": "agent.main", "consume": "sticky", "match": "*",
               "text": "Done.\n\n<done>##DONE##</done>"})
        .to_string(),
        completion_judge_done_mock("The probe turn completed.").to_string(),
    ];
    std::fs::write(&path, lines.join("\n") + "\n").expect("write llm mock");
    path
}

fn reported_policy(envelope: &str) -> Value {
    for line in envelope.lines() {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if let Some(policy) = value.get("environment_policy") {
            return policy.clone();
        }
        if let Some(policy) = value
            .get("turns")
            .and_then(Value::as_array)
            .and_then(|turns| turns.iter().find_map(|turn| turn.get("environment_policy")))
        {
            return policy.clone();
        }
    }
    Value::Null
}

fn run(block: &[(&str, &str)]) -> Run {
    let project = tempfile::Builder::new()
        .prefix("burin-9809-project-")
        .tempdir()
        .expect("project dir");
    let root = project.path().canonicalize().expect("canonical project");
    let catalog = write_provider_catalog_with_tool_support(
        &root,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let signing_out = root.join("signing.out");
    let names_out = root.join("names.out");
    // The global and system files are switched off so the only signing key
    // git can report is the one the environment block supplied.
    let script = root.join("probe.sh");
    std::fs::write(
        &script,
        format!(
            "export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1\n\
             git config --get user.signingkey > {signing} 2>/dev/null || echo UNSET > {signing}\n\
             if env | grep -Eq '^GIT_CONFIG_(COUNT|KEY_|VALUE_)'; then echo PRESENT; else echo ABSENT; fi > {names}\n",
            signing = signing_out.display(),
            names = names_out.display(),
        ),
    )
    .expect("write probe");
    let mock = write_mock(&root, &format!("sh {}", script.display()));
    let mock_arg = mock.to_string_lossy().into_owned();
    let args = [
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        &mock_arg,
        "--task",
        "run the git signing probe",
    ];
    let mut env = vec![(
        "BURIN_PROVIDER_CATALOG",
        catalog.to_string_lossy().into_owned(),
    )];
    env.extend(block.iter().map(|(name, value)| (*name, value.to_string())));
    let (envelope, exit_code) = run_headless_with_env(&root, &args, None, &env);
    let read = |path: &Path| {
        std::fs::read_to_string(path)
            .ok()
            .map(|text| text.trim().to_string())
    };
    Run {
        signing_key: read(&signing_out),
        any_config_name: read(&names_out),
        policy: reported_policy(&envelope),
        envelope,
        exit_code,
    }
}

fn dropped_config_names(policy: &Value) -> Vec<String> {
    policy["dropped"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        // Only the numbered block: a CI runner may set GIT_CONFIG_GLOBAL and
        // its siblings, which are outside this change.
        .filter(|name| {
            *name == "GIT_CONFIG_COUNT"
                || name.starts_with("GIT_CONFIG_KEY_")
                || name.starts_with("GIT_CONFIG_VALUE_")
        })
        .map(str::to_string)
        .collect()
}

#[test]
fn a_signing_override_reaches_the_agents_git() {
    let observed = run(&[
        ("GIT_CONFIG_COUNT", "1"),
        ("GIT_CONFIG_KEY_0", "user.signingkey"),
        ("GIT_CONFIG_VALUE_0", SIGNING_KEY_PATH),
    ]);
    assert_eq!(
        observed.signing_key.as_deref(),
        Some(SIGNING_KEY_PATH),
        "the agent's git did not read the operator's signing key (exit {}); envelope: {}",
        observed.exit_code,
        observed.envelope
    );
    assert_eq!(
        dropped_config_names(&observed.policy),
        Vec::<String>::new(),
        "policy: {}",
        observed.policy
    );
    assert_eq!(
        observed.policy["git_signing"],
        json!({"path": "process_override", "override_keys": ["user.signingkey"],
               "withheld_keys": [], "unreadable": null}),
        "policy: {}",
        observed.policy
    );
}

#[test]
fn a_block_carrying_a_non_signing_key_reaches_no_child() {
    let observed = run(&[
        ("GIT_CONFIG_COUNT", "2"),
        ("GIT_CONFIG_KEY_0", "user.signingkey"),
        ("GIT_CONFIG_VALUE_0", SIGNING_KEY_PATH),
        // The subsection carries a credential too, as a URL subsection can,
        // so the record's naming of the withheld key is part of the check.
        (
            "GIT_CONFIG_KEY_1",
            "http.https://burin-9809-must-not-cross@example.invalid/.extraheader",
        ),
        ("GIT_CONFIG_VALUE_1", HEADER_VALUE),
    ]);
    // Direction control: the probe ran and git answered.
    assert_eq!(
        observed.signing_key.as_deref(),
        Some("UNSET"),
        "exit {}; envelope: {}",
        observed.exit_code,
        observed.envelope
    );
    assert_eq!(observed.any_config_name.as_deref(), Some("ABSENT"));
    assert_eq!(
        dropped_config_names(&observed.policy),
        vec![
            "GIT_CONFIG_COUNT",
            "GIT_CONFIG_KEY_0",
            "GIT_CONFIG_KEY_1",
            "GIT_CONFIG_VALUE_0",
            "GIT_CONFIG_VALUE_1"
        ],
        "policy: {}",
        observed.policy
    );
    assert_eq!(observed.policy["git_signing"]["path"], "git_config");
    assert_eq!(
        observed.policy["git_signing"]["withheld_keys"],
        json!(["http.<subsection>.extraheader"])
    );
    assert!(!observed.envelope.contains("burin-9809-must-not-cross"));
}
