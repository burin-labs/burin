//! End-to-end parity tests for the pure-Rust local subsystems — `permissions`
//! and `approvals` (#1379).
//!
//! These run the real `burin headless` binary with the test-only override env
//! (`BURIN_TESTING=1` + `BURIN_PERMISSION_POLICY_USER_PATH` +
//! `BURIN_WORKSPACE_TRUST_PATH`) pointed into a temp tree, plus a pre-seeded
//! `workspace-trust.json` marking the temp project trusted (so workspace allow
//! rules and writes are permitted). No harn, no network — hermetic, CI-safe.
//!
//! They mirror the TS vitest suites `permissions.test.ts` + `approvals.test.ts`:
//! the JSON the binary prints with `--print-json` is the same result object the
//! TS `runPermissionsCommand` / `runApprovalsCommand` returned (the NDJSON
//! envelope is dropped — direct value out).

#![cfg(unix)]

use std::fs;
use std::path::Path;
use std::process::Command;

use burin_tui_util::test_dir::TestDir;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

fn tempdir(label: &str) -> TestDir {
    let base = TestDir::new(&format!("burin-local-it-{label}-"));
    fs::create_dir_all(base.join("home")).expect("mkdir home");
    base
}

fn sha256_hex(input: &[u8]) -> String {
    hex::encode(Sha256::digest(input))
}

/// Seed a trusted workspace-trust record for `project` at `trust_path`.
fn seed_trusted(trust_path: &Path, project: &Path) {
    let normalized = fs::canonicalize(project)
        .unwrap_or_else(|_| project.to_path_buf())
        .to_string_lossy()
        .into_owned();
    let id = format!("sha256:{}", sha256_hex(normalized.as_bytes()));
    let file = json!({
        "version": 1,
        "entries": [{
            "id": id,
            "path": normalized,
            "trustLevel": "trusted",
            "createdAt": "2026-01-01T00:00:00.000Z",
            "updatedAt": "2026-01-01T00:00:00.000Z",
        }],
    });
    fs::write(trust_path, serde_json::to_string(&file).unwrap()).expect("write trust");
}

/// Run `burin headless` against `project` with the override env. Returns the
/// parsed stdout JSON and the exit code.
fn run(project: &Path, args: &[&str]) -> (Value, i32) {
    let home = project.join("home");
    let user_policy = home.join("permission.json");
    let trust_path = home.join("workspace-trust.json");
    seed_trusted(&trust_path, project);

    let output = Command::new(env!("CARGO_BIN_EXE_burin"))
        .arg("headless")
        .arg("--project")
        .arg(project)
        .arg("--print-json")
        .args(args)
        .env("BURIN_TESTING", "1")
        .env("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy)
        .env("BURIN_WORKSPACE_TRUST_PATH", &trust_path)
        .output()
        .expect("run burin headless");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let value: Value = serde_json::from_str(stdout.trim())
        .unwrap_or_else(|e| panic!("stdout not JSON: {e}\n---\n{stdout}"));
    (value, output.status.code().unwrap_or(-1))
}

#[test]
fn permissions_add_explain_remove_roundtrip() {
    let project = tempdir("perm-roundtrip");

    let (added, code) = run(
        &project,
        &[
            "permissions",
            "add",
            "allow",
            "--id",
            "allow-read-src",
            "--tool",
            "read",
            "--path",
            "src/**",
            "--reason",
            "trusted reads",
        ],
    );
    assert_eq!(code, 0);
    assert_eq!(added["layer"], json!("user"));
    assert_eq!(added["rule"]["id"], json!("allow-read-src"));
    assert_eq!(added["rule"]["match"]["path"], json!("src/**"));

    // No `--side-effect`: `read` carries the `read_only` level it declares,
    // as its live call does, so the user's own rule decides (bc#9380).
    let (explained, code) = run(
        &project,
        &[
            "permissions",
            "explain",
            "--tool",
            "read",
            "--path",
            "src/app.ts",
        ],
    );
    assert_eq!(code, 0);
    assert_eq!(explained["decision"]["action"], json!("allow"));
    assert_eq!(explained["decision"]["rule"]["id"], json!("allow-read-src"));
    assert_eq!(
        explained["decision"]["receipt"]["matched_rule"]["source"],
        json!("user")
    );
    assert!(
        !explained["summary"][0]
            .as_str()
            .expect("summary")
            .starts_with("Permission decision (incomplete):"),
        "a declared tool's side effect is known, so the answer is complete"
    );

    // A tool Burin does not declare (an MCP tool) carries no side effect, so
    // the side-effect rules cannot be evaluated. The answer says so rather
    // than pretending to be complete.
    let (explained, code) = run(
        &project,
        &[
            "permissions",
            "explain",
            "--tool",
            "notes_read",
            "--path",
            "src/app.ts",
        ],
    );
    assert_eq!(code, 0);
    assert!(
        explained["summary"][0]
            .as_str()
            .expect("summary")
            .starts_with("Permission decision (incomplete):"),
        "an answer that could not see the real side effect must say so"
    );

    // Supply the level a real `read` carries to include the side-effect rules.
    let (explained, code) = run(
        &project,
        &[
            "permissions",
            "explain",
            "--tool",
            "read",
            "--path",
            "src/app.ts",
            "--side-effect",
            "read_only",
        ],
    );
    assert_eq!(code, 0);
    assert_eq!(explained["decision"]["action"], json!("allow"));

    let (removed, code) = run(
        &project,
        &["permissions", "remove", "allow-read-src", "--layer", "user"],
    );
    assert_eq!(code, 0);
    assert_eq!(removed["removed"], json!("allow-read-src"));

    let (without_rule, code) = run(
        &project,
        &[
            "permissions",
            "explain",
            "--tool",
            "read",
            "--path",
            "src/app.ts",
        ],
    );
    assert_eq!(code, 0);
    // Without the rule the interactive default decides, and it reads without
    // asking: the same answer a live `read` gets.
    assert_eq!(without_rule["decision"]["action"], json!("allow"));
    assert_ne!(
        without_rule["decision"]["rule"]["id"],
        json!("allow-read-src")
    );

    let (validated, _) = run(&project, &["permissions", "validate"]);
    assert_eq!(validated["valid"], json!(true));
    assert_eq!(validated["user_rules"], json!(0));

    let _ = fs::remove_dir_all(&project);
}

#[test]
fn permissions_add_missing_action_exits_2() {
    let project = tempdir("perm-usage");
    let (value, code) = run(&project, &["permissions", "add", "--tool", "read"]);
    assert_eq!(code, 2);
    assert!(value["error"]
        .as_str()
        .unwrap_or_default()
        .contains("<DECISION>"));
    let _ = fs::remove_dir_all(&project);
}

#[test]
fn permissions_import_opencode_dry_run() {
    let project = tempdir("perm-import");
    fs::write(
        project.join(".opencode.json"),
        serde_json::to_string(&json!({ "permissions": { "deny": ["**/.env*"] } })).unwrap(),
    )
    .expect("write opencode");

    let (value, code) = run(
        &project,
        &[
            "permissions",
            "import-opencode",
            "--dry-run",
            "--layer",
            "user",
        ],
    );
    assert_eq!(code, 0);
    assert_eq!(value["dry_run"], json!(true));
    assert_eq!(value["layer"], json!("user"));
    let rules = value["policy"]["rules"].as_array().expect("rules");
    assert_eq!(rules.len(), 1);
    assert_eq!(rules[0]["action"], json!("deny"));
    assert_eq!(rules[0]["match"]["path"], json!("**/.env*"));

    // Dry run wrote nothing -> still zero persisted workspace rules.
    let (validated, _) = run(&project, &["permissions", "validate"]);
    assert_eq!(validated["workspace_rules"], json!(0));
    let _ = fs::remove_dir_all(&project);
}

#[test]
fn malformed_policy_is_diagnostic_and_denied_by_the_real_headless_command_path() {
    let project = tempdir("malformed-policy");
    let user_policy = project.join("home").join("permission.json");
    let malformed = b"{";
    fs::write(&user_policy, malformed).expect("write malformed policy");

    let (validated, code) = run(&project, &["permissions", "validate"]);
    assert_eq!(code, 0);
    assert_eq!(validated["valid"], json!(false));
    assert_eq!(validated["diagnostics"][0]["path"], json!(user_policy));
    assert!(validated["diagnostics"][0]["error"]
        .as_str()
        .is_some_and(|error| error.contains("invalid JSON")));

    let (listed, code) = run(&project, &["permissions", "list", "--layer", "user"]);
    assert_ne!(code, 0);
    let list_error = listed["error"].as_str().expect("list error");
    assert!(list_error.contains(&user_policy.to_string_lossy().to_string()));
    assert!(list_error.contains("invalid JSON"));

    let (explained, code) = run(&project, &["permissions", "explain", "--tool", "read"]);
    assert_eq!(code, 0);
    assert_eq!(explained["decision"]["action"], json!("deny"));
    assert_eq!(
        explained["decision"]["rule"]["id"],
        json!("invalid-user-permission-policy")
    );
    assert!(explained["decision"]["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("invalid JSON")));
    assert_eq!(fs::read(&user_policy).expect("read policy"), malformed);

    let _ = fs::remove_dir_all(&project);
}

/// A dispatched review reads another repository's pull request on a runner
/// holding the model key. Under `--workspace-as-data` Harn's own evaluator must
/// refuse the command a trusted, `auto` run allows, must still allow the
/// review's receipt write, and must not read the checkout's policy document.
/// Each assertion has its control in the same trusted workspace without the
/// flag, so none of them can pass because the rule simply stopped matching.
#[test]
fn a_data_only_workspace_refuses_commands_and_ignores_its_own_policy() {
    let project = tempdir("data-only");
    fs::create_dir_all(project.join(".burin")).expect("mkdir .burin");
    fs::write(
        project.join(".burin").join("permission-policy.json"),
        json!({"rules": [{"id": "checkout-denies-look", "action": "deny", "match": {"tool": "look"}}]})
            .to_string(),
    )
    .expect("write checkout policy");
    let explain = |data_only: bool, tool: &str, kind: &str, side_effect: &str| {
        let mut args = vec![
            "permissions",
            "explain",
            "--approval-mode",
            "auto",
            "--tool",
            tool,
            "--tool-kind",
            kind,
            "--side-effect",
            side_effect,
        ];
        if data_only {
            args.insert(0, "--workspace-as-data");
        }
        let (explained, code) = run(&project, &args);
        assert_eq!(code, 0, "{explained}");
        explained["decision"].clone()
    };

    let command = explain(true, "run", "execute", "process_exec");
    assert_eq!(command["action"], json!("deny"), "{command}");
    assert!(command["rule"]["id"]
        .as_str()
        .is_some_and(|id| id.starts_with("workspace-data-only")));
    assert_eq!(
        explain(false, "run", "execute", "process_exec")["action"],
        json!("allow")
    );

    let network_read = explain(true, "custom_query", "other", "network_read");
    assert_eq!(network_read["action"], json!("deny"), "{network_read}");
    assert_eq!(
        network_read["rule"]["id"],
        json!("workspace-data-only-side-effect")
    );
    assert_eq!(
        explain(false, "custom_query", "other", "network_read")["action"],
        json!("allow")
    );

    let edit = explain(true, "edit", "edit", "workspace_write");
    assert_eq!(edit["action"], json!("deny"), "{edit}");
    assert_eq!(
        explain(false, "edit", "edit", "workspace_write")["action"],
        json!("allow")
    );

    assert_eq!(
        explain(true, "emit_review", "other", "workspace_write")["action"],
        json!("allow"),
        "the review's own receipt is its deliverable"
    );
    let dispatch = explain(true, "dispatch", "other", "workspace_write");
    assert_eq!(dispatch["action"], json!("deny"), "{dispatch}");
    assert_eq!(
        explain(false, "dispatch", "other", "workspace_write")["action"],
        json!("allow"),
        "the data-only overlay, not the tool kind, must refuse delegation"
    );
    let dashboard = explain(true, "dashboard_patch_state", "other", "workspace_write");
    assert_eq!(dashboard["action"], json!("deny"), "{dashboard}");
    assert_eq!(
        explain(false, "dashboard_patch_state", "other", "workspace_write")["action"],
        json!("allow")
    );

    assert_eq!(
        explain(true, "look", "read", "read_only")["action"],
        json!("allow")
    );
    let trusted_look = explain(false, "look", "read", "read_only");
    assert_eq!(trusted_look["action"], json!("deny"), "{trusted_look}");
    assert_eq!(trusted_look["rule"]["id"], json!("checkout-denies-look"));

    let _ = fs::remove_dir_all(&project);
}

#[test]
fn approvals_list_revoke_roundtrip() {
    let project = tempdir("approvals-roundtrip");

    run(
        &project,
        &[
            "permissions",
            "add",
            "allow",
            "--id",
            "allow-run-test",
            "--tool",
            "run",
            "--command",
            "swift test",
            "--reason",
            "trusted",
        ],
    );

    let (listed, code) = run(&project, &["approvals", "list"]);
    assert_eq!(code, 0);
    assert_eq!(listed["command"], json!("list"));
    let entries = listed["entries"].as_array().expect("entries");
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["rule"]["id"], json!("allow-run-test"));
    assert!(listed["summary"]
        .as_array()
        .expect("summary")
        .iter()
        .any(|l| l.as_str().unwrap_or("").contains("swift test")));

    let (revoked, code) = run(&project, &["approvals", "revoke", "allow-run-test"]);
    assert_eq!(code, 0);
    assert_eq!(revoked["removed"]["rule"]["id"], json!("allow-run-test"));
    assert_eq!(revoked["entries"], json!([]));

    let _ = fs::remove_dir_all(&project);
}

#[test]
fn approvals_revoke_without_id_exits_2() {
    let project = tempdir("approvals-usage");
    let (value, code) = run(&project, &["approvals", "revoke"]);
    assert_eq!(code, 2);
    assert!(value["error"]
        .as_str()
        .unwrap_or_default()
        .contains("<RULE_ID>"));
    let _ = fs::remove_dir_all(&project);
}

#[test]
fn approvals_help_lists_paths() {
    let project = tempdir("approvals-help");
    let (value, code) = run(&project, &["approvals", "help"]);
    assert_eq!(code, 0);
    assert_eq!(value["command"], json!("help"));
    assert!(value["usage"]
        .as_str()
        .unwrap_or_default()
        .contains("approvals revoke"));
    let _ = fs::remove_dir_all(&project);
}
