//! Every audit-relevant permission mutation leaves a receipt, and no read-only
//! permission command leaves one (#6472).
//!
//! Deliberately black-box: these drive `run_approvals` /
//! `run_permissions_with_evaluator` — the same entry points `burin approvals`
//! and `burin permissions` call — and then read the ledger off disk as bare
//! JSON. Nothing here imports the receipt types, so the file compiles and runs
//! unchanged against the revision that had no receipts at all, where the
//! ledger simply never appears. That is the falsifier: the probe in #6472
//! measured `approvals revoke` mutating the user policy with zero other
//! on-disk delta, and these assertions are what make that measurement false.

use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, MutexGuard};

use burin_tui_permissions::permission_policy::{Action, Evaluation, PolicyDocument, PolicyRequest};
use burin_tui_permissions::{run_approvals, run_permissions_with_evaluator, ActionArgs};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

/// A temp project plus a temp `~/.burin`, with the process-global path
/// overrides held for the duration.
///
/// The overrides are environment variables, so the guard serializes the whole
/// suite: two of these live at once would read each other's policy file.
struct Sandbox {
    _lock: MutexGuard<'static, ()>,
    saved: Vec<(&'static str, Option<OsString>)>,
    _temp: tempfile::TempDir,
    project: PathBuf,
    home_burin: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        static LOCK: Mutex<()> = Mutex::new(());
        let lock = LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let temp = tempfile::tempdir().expect("tempdir");
        let project = temp.path().join("project");
        let home_burin = temp.path().join("home").join(".burin");
        fs::create_dir_all(&project).expect("mkdir project");
        fs::create_dir_all(&home_burin).expect("mkdir home");

        let keys = [
            "BURIN_TESTING",
            "VITEST",
            "NODE_ENV",
            "BURIN_PERMISSION_POLICY_USER_PATH",
            "BURIN_WORKSPACE_TRUST_PATH",
        ];
        let saved = keys
            .iter()
            .map(|&key| (key, std::env::var_os(key)))
            .collect::<Vec<_>>();
        std::env::set_var("BURIN_TESTING", "1");
        std::env::remove_var("VITEST");
        std::env::remove_var("NODE_ENV");
        std::env::set_var(
            "BURIN_PERMISSION_POLICY_USER_PATH",
            home_burin.join("permission-policy.json"),
        );
        std::env::set_var(
            "BURIN_WORKSPACE_TRUST_PATH",
            home_burin.join("workspace-trust.json"),
        );

        Self {
            _lock: lock,
            saved,
            _temp: temp,
            project,
            home_burin,
        }
    }

    fn root(&self) -> String {
        self.project.to_string_lossy().into_owned()
    }

    fn user_policy(&self) -> PathBuf {
        self.home_burin.join("permission-policy.json")
    }

    /// The ledger the user layer's mutations belong in: beside the artifact,
    /// under the `.burin` that owns it.
    fn user_ledger(&self) -> PathBuf {
        self.home_burin.join("receipts").join("mutations.ndjson")
    }

    fn workspace_ledger(&self) -> PathBuf {
        self.project
            .join(".burin")
            .join("receipts")
            .join("mutations.ndjson")
    }

    /// Seed a remembered approval the way the interactive flow does, then
    /// clear the receipt it writes so a test starts from an empty ledger.
    fn seed_remembered_approval(&self) -> String {
        let rule = burin_tui_permissions::remember_path_approval(
            &self.root(),
            "fs_write",
            &[self
                .project
                .join("notes.txt")
                .to_string_lossy()
                .into_owned()],
        )
        .expect("remember");
        let _ = fs::remove_file(self.user_ledger());
        rule.id
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        for (key, value) in &self.saved {
            match value {
                Some(value) => std::env::set_var(key, value),
                None => std::env::remove_var(key),
            }
        }
    }
}

fn action(action: &str, rest: &[&str]) -> ActionArgs {
    ActionArgs::new(
        Some(action.to_string()),
        rest.iter().map(|value| (*value).to_string()).collect(),
    )
}

/// The evaluator injected by Harn-linked hosts. Only `permissions explain`
/// consults it, and no assertion here depends on the decision, so a fixed one
/// is enough to exercise the read-only path.
fn stub_evaluator(_: &PolicyDocument, _: &PolicyRequest) -> Evaluation {
    Evaluation {
        action: Action::Ask,
        rule: None,
        reason: "stub".to_string(),
        receipt: json!({}),
    }
}

fn run_permissions(root: &str, args: &ActionArgs) -> anyhow::Result<Value> {
    run_permissions_with_evaluator(root, args, stub_evaluator, None)
}

fn digest_of(path: &Path) -> Option<String> {
    fs::read(path)
        .ok()
        .map(|bytes| format!("sha256:{}", hex::encode(Sha256::digest(&bytes))))
}

fn receipts(ledger: &Path) -> Vec<Value> {
    let Ok(text) = fs::read_to_string(ledger) else {
        return Vec::new();
    };
    text.lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| serde_json::from_str::<Value>(line).expect("receipt line is JSON"))
        .collect()
}

/// The one spelling the ledger records for a location: canonical when the path
/// resolves, as given when it does not. Mirrors `mutation_receipt`'s own
/// normalization, so these tests assert the recorded value rather than the
/// caller's incidental spelling of it — macOS temp dirs sit under a
/// `/var` -> `/private/var` symlink, so the two differ on every run.
fn resolved(path: &std::path::Path) -> String {
    std::fs::canonicalize(path)
        .unwrap_or_else(|_| path.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

fn field<'a>(receipt: &'a Value, path: &[&str]) -> &'a str {
    let mut cursor = receipt;
    for key in path {
        cursor = &cursor[*key];
    }
    cursor
        .as_str()
        .unwrap_or_else(|| panic!("{path:?} missing from {receipt}"))
}

/// The #6472 headline: revoking a remembered approval left nothing behind but
/// the mutated policy file. This fails on that revision — the ledger is never
/// created — and passes once the approval store is enrolled.
#[test]
fn revoking_a_remembered_approval_writes_a_receipt() {
    let sandbox = Sandbox::new();
    let rule_id = sandbox.seed_remembered_approval();
    assert!(
        receipts(&sandbox.user_ledger()).is_empty(),
        "sandbox should start from an empty ledger"
    );

    run_approvals(&sandbox.root(), &action("revoke", &[&rule_id])).expect("revoke");

    let written = receipts(&sandbox.user_ledger());
    assert_eq!(
        written.len(),
        1,
        "expected exactly one receipt: {written:?}"
    );
    let receipt = &written[0];
    assert_eq!(
        field(receipt, &["schema"]),
        burin_tui_util::mutation_receipt::SCHEMA
    );
    assert_eq!(field(receipt, &["subsystem"]), "permission-policy");
    assert_eq!(field(receipt, &["action"]), "approval.revoke");
    assert_eq!(field(receipt, &["target", "id"]), rule_id);
    assert_eq!(field(receipt, &["target", "kind"]), "policy-rule");
    assert_eq!(field(receipt, &["target", "scope"]), "user");
    assert_eq!(field(receipt, &["outcome"]), "ok");
    // A policy write this host performed itself: the digests are a matched
    // pair it observed, not a delegate's report.
    assert_eq!(field(receipt, &["mode"]), "attested");
    assert!(!field(receipt, &["recorded_at"]).is_empty());
    assert!(!field(receipt, &["invocation", "id"]).is_empty());
    // The ledger records one canonical spelling per location regardless of how
    // the caller spelled it, so the expectation resolves the same way.
    assert_eq!(
        field(&receipt["artifacts"][0], &["path"]),
        resolved(&sandbox.user_policy())
    );
}

/// A receipt that does not describe the write it brackets is worse than none.
/// Digest the policy file independently, on both sides of the revoke, and
/// require the receipt to agree.
#[test]
fn the_receipt_digests_match_the_policy_file_actually_mutated() {
    let sandbox = Sandbox::new();
    let rule_id = sandbox.seed_remembered_approval();

    let before = digest_of(&sandbox.user_policy()).expect("policy exists before revoke");
    let before_bytes = fs::metadata(sandbox.user_policy()).expect("stat").len();
    run_approvals(&sandbox.root(), &action("revoke", &[&rule_id])).expect("revoke");
    let after = digest_of(&sandbox.user_policy()).expect("policy exists after revoke");

    assert_ne!(
        before, after,
        "the revoke must have changed the policy file"
    );

    let written = receipts(&sandbox.user_ledger());
    let receipt = &written[0];
    let artifact = &receipt["artifacts"][0];
    assert_eq!(receipt["artifacts"].as_array().expect("artifacts").len(), 1);
    assert_eq!(field(artifact, &["before", "digest"]), before);
    assert_eq!(field(artifact, &["after", "digest"]), after);
    assert_eq!(artifact["before"]["bytes"], json!(before_bytes));
    assert_eq!(field(artifact, &["before", "state"]), "file");
    assert_eq!(field(artifact, &["after", "state"]), "file");
    assert_eq!(receipt["changed"], json!(true));
    // The revoked rule is gone from the bytes the receipt attests to.
    let policy = fs::read_to_string(sandbox.user_policy()).expect("read policy");
    assert!(!policy.contains(&rule_id), "{policy}");
}

#[test]
fn permissions_add_and_remove_each_write_a_receipt() {
    let sandbox = Sandbox::new();

    run_permissions(
        &sandbox.root(),
        &action(
            "add",
            &[
                "allow",
                "--layer",
                "user",
                "--tool",
                "read",
                "--id",
                "allow-read",
            ],
        ),
    )
    .expect("add");
    run_permissions(
        &sandbox.root(),
        &action("remove", &["allow-read", "--layer", "user"]),
    )
    .expect("remove");

    let written = receipts(&sandbox.user_ledger());
    assert_eq!(written.len(), 2, "{written:?}");
    assert_eq!(field(&written[0], &["action"]), "rule.add");
    assert_eq!(field(&written[0], &["target", "id"]), "allow-read");
    assert_eq!(
        field(&written[0]["artifacts"][0], &["before", "state"]),
        "absent"
    );
    assert_eq!(
        field(&written[0]["artifacts"][0], &["after", "state"]),
        "file"
    );
    assert_eq!(field(&written[1], &["action"]), "rule.remove");
    assert_eq!(field(&written[1], &["target", "id"]), "allow-read");
    assert!(written
        .iter()
        .all(|receipt| receipt["changed"] == json!(true)));
}

/// `permissions add` and `approvals revoke` sit on opposite sides of the
/// `implemented` / `engine-driven` split, which #6472 shows says nothing about
/// recording. Both are recorded here, and the ledger distinguishes them by
/// what they did rather than by how they dispatched.
#[test]
fn remembering_and_revoking_are_distinguishable_in_the_ledger() {
    let sandbox = Sandbox::new();
    let rule_id = burin_tui_permissions::remember_path_approval(
        &sandbox.root(),
        "fs_write",
        &[sandbox
            .project
            .join("notes.txt")
            .to_string_lossy()
            .into_owned()],
    )
    .expect("remember")
    .id;
    run_approvals(&sandbox.root(), &action("revoke", &[&rule_id])).expect("revoke");

    let actions = receipts(&sandbox.user_ledger())
        .iter()
        .map(|receipt| field(receipt, &["action"]).to_string())
        .collect::<Vec<_>>();
    assert_eq!(actions, vec!["approval.remember", "approval.revoke"]);
}

fn git(root: &Path, args: &[&str]) {
    // A person's signing config names a key the agent sandbox cannot read.
    let output = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .output()
        .expect("run git");
    assert!(
        output.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn non_git_workspace_keeps_directory_local_literal_approvals() {
    use burin_tui_permissions::{path_approval_is_remembered, remember_path_approval};

    let sandbox = Sandbox::new();
    let path = sandbox.project.join("notes[1]*.md");
    let location = path.to_string_lossy().into_owned();
    let rule = remember_path_approval(&sandbox.root(), "fs_write", std::slice::from_ref(&location))
        .expect("remember");
    assert!(rule.approval_memory_family.is_none());
    assert!(path_approval_is_remembered(
        &sandbox.root(),
        "fs_write",
        &location
    ));
    assert!(!path_approval_is_remembered(
        &sandbox.root(),
        "fs_write",
        &sandbox.project.join("notes1A.md").to_string_lossy()
    ));
}

#[test]
fn remembered_approval_is_literal_and_revocable_across_one_worktree_family() {
    use burin_tui_permissions::{path_approval_is_remembered, remember_path_approval};

    let sandbox = Sandbox::new();
    let root = sandbox.project.clone();
    let peer = sandbox._temp.path().join("peer");
    let unrelated = sandbox._temp.path().join("unrelated");
    let outside = sandbox._temp.path().join("outside");
    let approved = "src/report[2024]*.md";

    git(&root, &["init", "--initial-branch=main"]);
    fs::create_dir_all(root.join("src")).expect("src");
    fs::write(root.join(approved), "literal").expect("source file");
    fs::create_dir_all(root.join("src/linked")).expect("linked directory");
    fs::write(root.join("src/linked/escape.md"), "inside").expect("linked file");
    git(&root, &["add", "."]);
    git(
        &root,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "seed",
        ],
    );
    git(
        &root,
        &[
            "worktree",
            "add",
            "-b",
            "peer",
            peer.to_str().expect("peer path"),
        ],
    );
    fs::create_dir_all(&unrelated).expect("unrelated root");
    git(&unrelated, &["init", "--initial-branch=main"]);
    fs::create_dir_all(unrelated.join("src")).expect("unrelated src");
    fs::write(unrelated.join(approved), "unrelated").expect("unrelated file");
    fs::create_dir_all(&outside).expect("outside");

    let rule = remember_path_approval(
        &root.to_string_lossy(),
        "fs_write",
        &[root.join(approved).to_string_lossy().into_owned()],
    )
    .expect("remember");
    let policy: Value = serde_json::from_str(&fs::read_to_string(sandbox.user_policy()).unwrap())
        .expect("policy JSON");
    assert_eq!(policy["rules"][0]["match"]["path"], approved);
    assert!(policy["rules"][0]["approval_memory_family"]
        .as_str()
        .is_some_and(|family| family.starts_with("sha256:")));
    let listed = run_approvals(&peer.to_string_lossy(), &action("list", &[])).expect("list");
    assert!(listed["summary"]
        .as_array()
        .is_some_and(|lines| lines.iter().any(|line| {
            line.as_str()
                .is_some_and(|text| text.contains("all worktrees of this repository"))
        })));
    assert!(path_approval_is_remembered(
        &peer.to_string_lossy(),
        "fs_write",
        &peer.join(approved).to_string_lossy()
    ));
    assert!(!path_approval_is_remembered(
        &unrelated.to_string_lossy(),
        "fs_write",
        &unrelated.join(approved).to_string_lossy()
    ));
    assert!(!path_approval_is_remembered(
        &peer.to_string_lossy(),
        "fs_write",
        &peer.join("src/report2024A.md").to_string_lossy()
    ));
    assert!(!path_approval_is_remembered(
        &peer.to_string_lossy(),
        "fs_read",
        &peer.join(approved).to_string_lossy()
    ));
    let escape = root.join("src/../../outside/escape.md");
    assert!(remember_path_approval(
        &root.to_string_lossy(),
        "fs_write",
        &[escape.to_string_lossy().into_owned()]
    )
    .is_err());

    #[cfg(unix)]
    {
        remember_path_approval(
            &root.to_string_lossy(),
            "fs_write",
            &[root
                .join("src/linked/escape.md")
                .to_string_lossy()
                .into_owned()],
        )
        .expect("remember inside path");
        fs::remove_file(peer.join("src/linked/escape.md")).expect("remove peer file");
        fs::remove_dir(peer.join("src/linked")).expect("remove peer directory");
        std::os::unix::fs::symlink(&outside, peer.join("src/linked")).expect("peer symlink");
        assert!(!path_approval_is_remembered(
            &peer.to_string_lossy(),
            "fs_write",
            &peer.join("src/linked/escape.md").to_string_lossy()
        ));
        std::os::unix::fs::symlink(&outside, root.join("src/escape")).expect("root symlink");
        assert!(remember_path_approval(
            &root.to_string_lossy(),
            "fs_write",
            &[root
                .join("src/escape/escape.md")
                .to_string_lossy()
                .into_owned()]
        )
        .is_err());
    }

    burin_tui_permissions::permission_policy::revoke_approval_memory_rule(
        &peer.to_string_lossy(),
        &rule.id,
        None,
    )
    .expect("revoke")
    .expect("existing rule");
    assert!(!path_approval_is_remembered(
        &peer.to_string_lossy(),
        "fs_write",
        &peer.join(approved).to_string_lossy()
    ));
}

/// The other half of the boundary: reading policy is not mutating it, and a
/// ledger that fills up with reads is not an audit trail.
#[test]
fn read_only_permission_commands_write_no_receipt() {
    let sandbox = Sandbox::new();
    let rule_id = sandbox.seed_remembered_approval();

    run_approvals(&sandbox.root(), &action("list", &[])).expect("approvals list");
    run_approvals(&sandbox.root(), &action("help", &[])).expect("approvals help");
    run_permissions(&sandbox.root(), &action("list", &[])).expect("permissions list");
    run_permissions(&sandbox.root(), &action("validate", &[])).expect("permissions validate");
    run_permissions(
        &sandbox.root(),
        &action("explain", &["--tool", "read", "--path", "notes.txt"]),
    )
    .expect("permissions explain");

    assert!(
        receipts(&sandbox.user_ledger()).is_empty(),
        "read-only commands wrote to the user ledger"
    );
    assert!(
        receipts(&sandbox.workspace_ledger()).is_empty(),
        "read-only commands wrote to the workspace ledger"
    );
    // The rule they read is still there; nothing about this test mutated it.
    let policy = fs::read_to_string(sandbox.user_policy()).expect("read policy");
    assert!(policy.contains(&rule_id));
}

/// A refused privileged mutation is itself audit-relevant, and refusing it
/// must not silently drop the attempt.
#[test]
fn a_refused_mutation_is_recorded_with_the_artifact_unchanged() {
    let sandbox = Sandbox::new();
    fs::write(
        sandbox.user_policy(),
        r#"{"version":1,"managed":true,"rules":[]}"#,
    )
    .expect("seed managed policy");
    let before = digest_of(&sandbox.user_policy()).expect("policy exists");

    let error = run_permissions(
        &sandbox.root(),
        &action(
            "add",
            &[
                "allow",
                "--layer",
                "user",
                "--tool",
                "read",
                "--id",
                "allow-read",
            ],
        ),
    )
    .expect_err("managed policy refuses edits");
    assert!(error.to_string().contains("managed"), "{error}");

    let written = receipts(&sandbox.user_ledger());
    assert_eq!(written.len(), 1, "{written:?}");
    assert_eq!(field(&written[0], &["outcome"]), "error");
    assert_eq!(field(&written[0], &["action"]), "rule.add");
    assert_eq!(written[0]["changed"], json!(false));
    assert_eq!(
        digest_of(&sandbox.user_policy()).as_deref(),
        Some(before.as_str())
    );
}

/// The ledger follows the artifact, not the working directory: a workspace
/// rule is recorded in the project, a user rule in the user's `.burin`.
#[test]
fn the_ledger_lives_beside_the_policy_layer_it_records() {
    let sandbox = Sandbox::new();
    // Workspace writes require workspace trust, keyed by realpath.
    let canonical = fs::canonicalize(&sandbox.project).expect("canonicalize");
    let trust_id = format!(
        "sha256:{}",
        hex::encode(Sha256::digest(canonical.to_string_lossy().as_bytes()))
    );
    fs::write(
        sandbox.home_burin.join("workspace-trust.json"),
        serde_json::to_string(&json!({
            "entries": [{ "id": trust_id, "trustLevel": "trusted" }]
        }))
        .expect("serialize trust"),
    )
    .expect("seed trust");

    run_permissions(
        &sandbox.root(),
        &action(
            "add",
            &[
                "deny",
                "--layer",
                "workspace",
                "--path",
                "**/.env*",
                "--id",
                "deny-env",
            ],
        ),
    )
    .expect("workspace add");

    let workspace = receipts(&sandbox.workspace_ledger());
    assert_eq!(workspace.len(), 1, "{workspace:?}");
    assert_eq!(field(&workspace[0], &["target", "scope"]), "workspace");
    assert_eq!(
        field(&workspace[0]["artifacts"][0], &["path"]),
        resolved(
            &sandbox
                .project
                .join(".burin")
                .join("permission-policy.json")
        )
    );
    assert!(
        receipts(&sandbox.user_ledger()).is_empty(),
        "a workspace mutation must not land in the user ledger"
    );
}

/// Recording must not itself become the "a failed command left an artifact
/// behind" defect. An untrusted workspace was never opened, so the refusal
/// leaves the project exactly as it found it — no `.burin/`, no ledger.
#[test]
fn a_workspace_write_refused_for_lack_of_trust_creates_nothing() {
    let sandbox = Sandbox::new();

    let error = run_permissions(
        &sandbox.root(),
        &action(
            "add",
            &[
                "deny",
                "--layer",
                "workspace",
                "--tool",
                "run",
                "--id",
                "deny-run",
            ],
        ),
    )
    .expect_err("untrusted workspace refuses writes");
    assert!(error.to_string().contains("workspace trust"), "{error}");

    assert!(
        !sandbox.project.join(".burin").exists(),
        "a refused workspace write materialized .burin/"
    );
    assert!(receipts(&sandbox.workspace_ledger()).is_empty());
    assert!(receipts(&sandbox.user_ledger()).is_empty());
}

/// The whole-layer write is gated by the same trust as the per-rule writes
/// (#6504).
///
/// `import-opencode` derives a policy from a file that lives *in the
/// repository* and, with no flags, writes it to the workspace layer. That is
/// the widest blast radius in the store on the path a checkout's own contents
/// can reach, so an untrusted workspace must leave the project exactly as it
/// found it. The trusted half is the positive control: without it the negative
/// assertion would also pass for an import that never worked at all.
#[test]
fn an_untrusted_workspace_cannot_import_a_whole_policy_layer() {
    let sandbox = Sandbox::new();
    fs::write(
        sandbox.project.join(".opencode.json"),
        json!({ "permissions": { "deny": ["**/.env*"] } }).to_string(),
    )
    .expect("write .opencode.json");

    let error = run_permissions(&sandbox.root(), &action("import-opencode", &[]))
        .expect_err("untrusted workspace refuses a whole-layer import");
    assert!(error.to_string().contains("workspace trust"), "{error}");

    assert!(
        !sandbox.project.join(".burin").exists(),
        "a refused import materialized .burin/"
    );
    assert!(receipts(&sandbox.workspace_ledger()).is_empty());
    assert!(receipts(&sandbox.user_ledger()).is_empty());

    // Positive control: the same import lands once the workspace is trusted.
    run_permissions(&sandbox.root(), &action("trust", &[])).expect("trust");
    run_permissions(&sandbox.root(), &action("import-opencode", &[])).expect("import");
    assert!(
        sandbox
            .project
            .join(".burin")
            .join("permission-policy.json")
            .is_file(),
        "a trusted import must write the workspace layer"
    );
    let workspace = receipts(&sandbox.workspace_ledger());
    assert_eq!(workspace.len(), 1);
    assert_eq!(field(&workspace[0], &["action"]), "layer.import");
}

/// `~/.burin` holds the user's own configuration; the default-deny marker that
/// makes a project-local `.burin` self-ignoring must never be written there.
#[test]
fn recording_a_user_layer_mutation_leaves_no_ignore_marker_in_the_users_burin() {
    let sandbox = Sandbox::new();
    let rule_id = sandbox.seed_remembered_approval();
    run_approvals(&sandbox.root(), &action("revoke", &[&rule_id])).expect("revoke");

    assert!(sandbox.user_ledger().is_file());
    assert!(!sandbox.home_burin.join(".gitignore").exists());
}

#[test]
fn malformed_user_policy_blocks_mutation_and_preserves_the_original_bytes() {
    let sandbox = Sandbox::new();
    let malformed = b"{";
    fs::write(sandbox.user_policy(), malformed).expect("write malformed policy");

    let validated =
        run_permissions(&sandbox.root(), &action("validate", &[])).expect("validate reports");
    assert_eq!(validated["valid"], json!(false));
    assert_eq!(
        validated["diagnostics"][0]["path"],
        json!(sandbox.user_policy().to_string_lossy())
    );
    assert!(
        validated["diagnostics"][0]["error"]
            .as_str()
            .is_some_and(|error| error.contains("invalid JSON")),
        "{validated}"
    );

    let list_error = run_permissions(&sandbox.root(), &action("list", &["--layer", "user"]))
        .expect_err("listing an invalid layer must surface its diagnostic");
    let list_message = list_error.to_string();
    assert!(
        list_message.contains(&sandbox.user_policy().to_string_lossy().to_string()),
        "{list_message}"
    );
    assert!(list_message.contains("invalid JSON"), "{list_message}");

    fs::write(
        sandbox.project.join(".opencode.json"),
        r#"{"permissions":{"deny":["**/.env*"]}}"#,
    )
    .expect("write import source");
    let import_error = run_permissions(
        &sandbox.root(),
        &action("import-opencode", &["--layer", "user"]),
    )
    .expect_err("whole-layer import must not overwrite an invalid policy");
    assert!(
        import_error
            .to_string()
            .contains(&sandbox.user_policy().to_string_lossy().to_string()),
        "{import_error}"
    );
    assert_eq!(
        fs::read(sandbox.user_policy()).expect("read policy"),
        malformed
    );

    let error = run_permissions(
        &sandbox.root(),
        &action(
            "add",
            &[
                "deny", "--layer", "user", "--tool", "run", "--id", "deny-run",
            ],
        ),
    )
    .expect_err("invalid policy must refuse a writer");

    let message = error.to_string();
    assert!(message.contains(&sandbox.user_policy().to_string_lossy().to_string()));
    assert!(message.contains("invalid JSON"), "{message}");
    assert_eq!(
        fs::read(sandbox.user_policy()).expect("read policy"),
        malformed
    );
}
