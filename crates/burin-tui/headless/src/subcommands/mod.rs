//! Subcommand handlers. Each returns `Result<serde_json::Value>`; the runner
//! ([`crate::runner`]) serializes the value and maps errors to exit codes.
//!
//! Tiers, matching [`crate::cli::ImplStatus`]:
//! - **implemented** — Rust adapters with no in-process engine (help, version,
//!   echo, commands, status, env, sessions, diagnose, preflight, check).
//!   Status/env/diagnose/preflight/check and session run inspection shell to a
//!   short-lived Harn command; their semantics stay Harn-owned.
//! - **engine-driven** — drive the in-process Harn engine (agent, scan,
//!   permissions).
//! - **harn-delegated** — thin `harn`-exec shims via [`harn_driver`]
//!   (context, eval, import, learn, librarian, plan-review, pr-monitor, repo-hud, setup,
//!   teardown, path-metadata, subagents, repl, persona, merge-captain, agents).
//! - **local** — pure-Rust local-subsystem ports with no harn/engine:
//!   `keys` (provider credentials through the canonical host store);
//!   `import-pack` (shared `.harnpack` preview/trust/run helper);
//!   `approvals`/`permissions` (the permission-policy rule engine over on-disk
//!   policy documents, in `burin-tui-permissions`); `channels`
//!   (reads receipts from Harn's canonical project session store,
//!   with a harn-delegated `emit` action); `workflow` (uses the shared
//!   `burin-tui-util` workflow supervisor runner); and the local-agent-server
//!   HTTP/discovery subsystem `serve`/`attach` in [`agent_server`] (`serve` spawns
//!   `harn serve api` + writes a discovery handle; `attach` is a `reqwest` HTTP
//!   client). No subcommand is stubbed anymore.

mod agent_server;
mod channels;
mod checkpoints;
mod delegated;
mod engine;
mod harn_driver;
mod keys;
#[cfg(test)]
#[path = "selfcontained/lifecycle_refresh_tests.rs"]
mod lifecycle_refresh_tests;
mod sandbox_probe;
mod selfcontained;
mod session_control;
mod session_export;
mod session_history;
mod session_receipts;
mod session_runs;
mod setup;
mod triage;
mod workflow;

pub use agent_server::{run_attach, run_serve};
pub use channels::run_channels;
pub use checkpoints::run_checkpoint;
pub use delegated::{
    run_agents, run_context, run_import, run_learn, run_librarian, run_memory, run_merge_captain,
    run_path_metadata, run_persona, run_plan_review, run_pr_monitor, run_repl, run_repo_hud,
    run_subagents,
};
pub use engine::{run_agent, run_scan};
pub use keys::run_keys;
mod model_resolution;
pub use model_resolution::run_resolve_model;
pub use sandbox_probe::run_sandbox;
pub use selfcontained::{
    run_check, run_commands, run_diagnose, run_echo, run_env, run_gui_handoff, run_help,
    run_preflight, run_sessions, run_status, run_version,
};
pub use session_control::run_session_control;
pub use setup::run_setup;
pub use triage::run_triage;
pub use workflow::run_workflow;

use anyhow::Result;
use serde_json::Value;

use burin_tui_permissions::permission_policy::TrustLevel;

use crate::cli::{ActionArgs, PassthroughArgs};

/// `approvals` — shared local approval-memory command surface.
pub fn run_approvals(project_root: &str, args: &ActionArgs) -> Result<Value> {
    let shared = burin_tui_permissions::ActionArgs::new(args.action.clone(), args.rest.clone());
    burin_tui_permissions::run_approvals(project_root, &shared)
}

/// `permissions` — shared local permission-policy command surface.
///
/// `explicit_trust` is the invocation's workspace-trust posture, the same value
/// the `agent` surface evaluates under (bc#7536).
pub fn run_permissions(
    project_root: &str,
    args: &ActionArgs,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    let shared = burin_tui_permissions::ActionArgs::new(args.action.clone(), args.rest.clone());
    burin_tui_permissions::run_permissions_with_evaluator(
        project_root,
        &shared,
        burin_tui_engine::evaluate_permission_policy,
        explicit_trust,
    )
}

/// `import-pack` — shared local harnpack import + receipt flow.
pub fn run_import_pack(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let outcome =
        burin_tui_util::harnpack_import::run_import_pack_command(project_root, &args.args)?;
    Ok(serde_json::to_value(outcome)?)
}

#[cfg(test)]
mod permission_path_tests {
    use super::*;

    use burin_tui_permissions::permission_policy::workspace_trust_denies_mutations;
    use burin_tui_util::test_env;

    /// bc#7536, the paired evaluator-path control the issue asks for.
    ///
    /// The pinned 25-case fidelity read stamped `workspace-untrusted-read-only`
    /// before every trial, including the twelve that went on to write files and
    /// run commands. The canary was not wrong about the document it read: it
    /// read the one `permissions explain` built with a hard-coded `None`, while
    /// the agent beside it ran with `--trust-workspace`. An instrument that
    /// answers `deny` on the allowed and the refused arm alike measures nothing.
    ///
    /// The falsifier is direction plus reachability. Both arms must name the
    /// Harn evaluator, so neither is a silent fallback; the verdict must flip
    /// between them; and `explain`'s posture must equal what the agent surface's
    /// own predicate resolves from the same argument. Revert the `explicit_trust`
    /// thread and the trusted arm returns to `deny` — the test does not pass
    /// vacuously on an environment that happens to allow everything, because the
    /// untrusted arm pins the refusal it must differ from.
    #[test]
    fn permissions_explain_answers_under_the_trust_posture_the_agent_runs_with() {
        let temp = tempfile::tempdir().expect("temp project");
        let _env = test_env::permission_policy(
            &temp.path().join("user-policy.json"),
            &temp.path().join("workspace-trust.json"),
        );
        let root = temp.path().to_str().expect("utf-8 project root");

        // The canary's write probe, with the level corrected to the one Harn's
        // ladder declares. The canary shipped `file_write`, which is not on the
        // ladder at all, so its write arm could only ever answer `allow`; the
        // refusal the pinned read recorded came from the exec arm. Both defects
        // are the same instrument failure, and the test below pins the other
        // half of it.
        let write_probe = ActionArgs {
            action: Some("explain".to_string()),
            rest: vec![
                "--tool".to_string(),
                "edit".to_string(),
                "--side-effect".to_string(),
                "workspace_write".to_string(),
                "--approval-mode".to_string(),
                "auto".to_string(),
            ],
        };

        let untrusted = run_permissions(root, &write_probe, None).expect("untrusted arm");
        let trusted =
            run_permissions(root, &write_probe, Some(TrustLevel::Trusted)).expect("trusted arm");

        for (label, arm) in [("untrusted", &untrusted), ("trusted", &trusted)] {
            assert_eq!(
                arm["decision"]["evaluator"], "harn.permission_policy_decision.v1",
                "the {label} arm must be answered by the live resolver, not a fallback: {arm}"
            );
        }

        assert_eq!(
            untrusted["decision"]["action"], "deny",
            "an unacknowledged workspace still refuses the write: {untrusted}"
        );
        assert_eq!(
            untrusted["decision"]["receipt"]["matched_rule"]["id"], "workspace-untrusted-read-only",
            "{untrusted}"
        );
        assert_ne!(
            trusted["decision"]["action"], "deny",
            "the acknowledged arm must not carry the refusal the agent never met: {trusted}"
        );
        assert_ne!(
            trusted["decision"]["receipt"]["matched_rule"]["id"], "workspace-untrusted-read-only",
            "{trusted}"
        );

        // The posture `explain` reports is the one the agent surface resolves
        // from the same argument, so the two surfaces cannot drift apart.
        assert_eq!(untrusted["workspace_trust"]["effective"], "untrusted");
        assert_eq!(untrusted["workspace_trust"]["acknowledged"], false);
        assert_eq!(untrusted["workspace_trust"]["source"], "ledger");
        assert_eq!(trusted["workspace_trust"]["effective"], "trusted");
        assert_eq!(trusted["workspace_trust"]["acknowledged"], true);
        assert_eq!(trusted["workspace_trust"]["source"], "invocation");
        assert!(
            workspace_trust_denies_mutations(root, None),
            "agent-surface predicate must agree with the untrusted arm"
        );
        assert!(
            !workspace_trust_denies_mutations(root, Some(TrustLevel::Trusted)),
            "agent-surface predicate must agree with the trusted arm"
        );
    }

    /// bc#7536, the other half: a level Harn does not declare must be refused,
    /// not answered. `file_write` is the canary's own spelling, and the ladder
    /// has no such rung, so the request it built could not match a side-effect
    /// rule and came back `allow` on a workspace that denies every write.
    #[test]
    fn permissions_explain_refuses_a_side_effect_level_harn_does_not_declare() {
        let temp = tempfile::tempdir().expect("temp project");
        let _env = test_env::permission_policy(
            &temp.path().join("user-policy.json"),
            &temp.path().join("workspace-trust.json"),
        );
        let probe = |level: &str| {
            run_permissions(
                temp.path().to_str().expect("utf-8 project root"),
                &ActionArgs {
                    action: Some("explain".to_string()),
                    rest: vec![
                        "--tool".to_string(),
                        "edit".to_string(),
                        "--side-effect".to_string(),
                        level.to_string(),
                        "--approval-mode".to_string(),
                        "auto".to_string(),
                    ],
                },
                None,
            )
        };

        let error = probe("file_write").expect_err("an undeclared level must not be answered");
        let message = format!("{error:#}");
        assert!(
            message.contains("[usage]") && message.contains("file_write"),
            "the refusal must name the level the caller asked for: {message}"
        );
        assert!(
            message.contains("workspace_write"),
            "the refusal must name the ladder so the caller can correct it: {message}"
        );

        // The negative control: the real rung is still answered, so this is a
        // vocabulary check and not a blanket refusal of `--side-effect`.
        probe("workspace_write").expect("a declared level is still answered");
    }

    #[test]
    fn headless_permissions_explain_proves_harn_evaluator_fired() {
        let temp = tempfile::tempdir().expect("temp project");
        let _env = test_env::permission_policy(
            &temp.path().join("user-policy.json"),
            &temp.path().join("workspace-trust.json"),
        );
        let args = ActionArgs {
            action: Some("explain".to_string()),
            rest: vec![
                "--tool".to_string(),
                "receipt_probe".to_string(),
                "--approval-mode".to_string(),
                "prompt".to_string(),
            ],
        };

        let result = run_permissions(temp.path().to_str().unwrap(), &args, None).expect("explain");

        assert_eq!(result["decision"]["action"], "ask");
        assert_eq!(
            result["decision"]["evaluator"],
            "harn.permission_policy_decision.v1"
        );
        assert_eq!(
            result["decision"]["receipt"]["matched_rule"]["id"],
            "mode-prompt-all"
        );

        let desktop_args = ActionArgs {
            action: Some("explain".to_string()),
            rest: vec![
                "--tool".to_string(),
                "computer".to_string(),
                "--side-effect".to_string(),
                "desktop_control".to_string(),
                "--approval-mode".to_string(),
                "prompt-writes".to_string(),
            ],
        };
        let desktop =
            run_permissions(temp.path().to_str().unwrap(), &desktop_args, None).expect("explain");

        assert_eq!(desktop["decision"]["action"], "deny");
        assert_eq!(
            desktop["decision"]["receipt"]["matched_rule"]["id"],
            "workspace-untrusted-read-only"
        );
    }

    /// bc#7555, through the exact command the issue ran. `explain` returned
    /// `allow` for a path the run denied as outside the workspace, because it
    /// never modelled the boundary. It now reports the run's own `deny`, from
    /// the same Harn guard with the same reason, and an in-workspace control
    /// stays `allow` so the fix is not a blanket refusal.
    #[test]
    fn headless_permissions_explain_denies_a_path_outside_the_workspace() {
        let temp = tempfile::tempdir().expect("temp project");
        let _env = test_env::permission_policy(
            &temp.path().join("user-policy.json"),
            &temp.path().join("workspace-trust.json"),
        );
        let outside = tempfile::tempdir().expect("outside dir");
        let outside_file = outside
            .path()
            .join("some-file.md")
            .to_string_lossy()
            .into_owned();
        let explain = |path: &str| {
            run_permissions(
                temp.path().to_str().unwrap(),
                &ActionArgs {
                    action: Some("explain".to_string()),
                    rest: vec![
                        "--tool".to_string(),
                        "look".to_string(),
                        "--path".to_string(),
                        path.to_string(),
                        "--approval-mode".to_string(),
                        "auto".to_string(),
                    ],
                },
                None,
            )
            .expect("explain")
        };

        let denied = explain(&outside_file);
        assert_eq!(denied["decision"]["action"], "deny", "{denied}");
        assert_eq!(
            denied["decision"]["evaluator"],
            "harn.permission_policy_decision.v1"
        );
        assert_eq!(
            denied["decision"]["receipt"]["matched_rule"]["source"],
            "default_external_path"
        );
        let reason = denied["decision"]["reason"].as_str().expect("reason");
        assert!(
            reason.ends_with("is outside the workspace and no external root allows it"),
            "reason must match the live denial: {reason}"
        );
        assert_eq!(
            denied["request"]["workspaceBoundary"]["root"],
            temp.path().to_str().unwrap()
        );

        let allowed = explain("README.md");
        assert_eq!(allowed["decision"]["action"], "allow", "{allowed}");

        // The gate inventory rides along on every answer, so the allow above
        // is qualified in the same breath.
        let gates = allowed["gates"].as_array().expect("gates");
        assert!(gates
            .iter()
            .any(|gate| gate["gate"] == "sandbox" && gate["evaluated"] == false));
    }
}
