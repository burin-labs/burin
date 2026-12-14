//! Typed Burin adapter over Harn's canonical command-risk scanner.
//!
//! Harn owns shell parsing and destructive/catastrophic classification. Burin
//! only maps Harn's stable scan vocabulary into the product's binary execution
//! decision so every runtime-capable surface uses the same owner.
//!
//! The `git stash` family is deliberately not part of the denied discard
//! vocabulary. Stashing moves work aside; it does not destroy it, and `git
//! stash list` recovers it. Denying it would add a rule that blocks a normal
//! workflow without preventing a loss, which reads as protection while
//! providing none. Denials here are for commands whose effect cannot be undone.

use harn_vm::orchestration::command_risk_scan_json;
use serde_json::{json, Value};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CommandRiskDecision {
    Allow,
    HardDeny { reason: String },
}

impl CommandRiskDecision {
    pub fn hard_denial_reason(&self) -> Option<&str> {
        match self {
            Self::Allow => None,
            Self::HardDeny { reason } => Some(reason),
        }
    }
}

pub fn scan_shell_command(command: &str, workspace_roots: &[&str]) -> CommandRiskDecision {
    scan(json!({
        "request": {
            "mode": "shell",
            "command": command,
            "cwd": workspace_roots.first().copied().unwrap_or(""),
        },
        "workspace_roots": workspace_roots,
    }))
}

pub fn scan_argv_command(argv: &[String], workspace_roots: &[&str]) -> CommandRiskDecision {
    scan(json!({
        "request": {
            "mode": "argv",
            "argv": argv,
            "cwd": workspace_roots.first().copied().unwrap_or(""),
        },
        "workspace_roots": workspace_roots,
    }))
}

fn scan(context: Value) -> CommandRiskDecision {
    decision_from_scan(&command_risk_scan_json(&context, None))
}

fn decision_from_scan(result: &Value) -> CommandRiskDecision {
    let labels = result
        .get("risk_labels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>();
    let destructive = labels
        .iter()
        .any(|label| matches!(*label, "destructive" | "catastrophic"));
    if !destructive {
        return CommandRiskDecision::Allow;
    }

    let rationale = result
        .get("catastrophic_reason")
        .or_else(|| result.get("rationale"))
        .and_then(Value::as_str)
        .unwrap_or("destructive or catastrophic command detected");
    CommandRiskDecision::HardDeny {
        reason: format!("Harn command-risk scanner hard denial: {rationale}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Matrix {
        workspace_roots: Vec<String>,
        cases: Vec<Case>,
    }

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Case {
        command: String,
        expected: String,
        #[serde(default)]
        workspace_roots: Option<Vec<String>>,
    }

    #[test]
    fn historical_burin_matrix_is_classified_by_harn() {
        let matrix: Matrix = serde_json::from_str(include_str!(
            "../../fixtures/destructive-command-matrix.json"
        ))
        .expect("valid destructive command matrix");

        let mut mismatches = Vec::new();
        for case in matrix.cases {
            let roots = case
                .workspace_roots
                .as_ref()
                .unwrap_or(&matrix.workspace_roots);
            let root_refs = roots.iter().map(String::as_str).collect::<Vec<_>>();
            let decision = scan_shell_command(&case.command, &root_refs);
            match case.expected.as_str() {
                "hardDeny" if !matches!(decision, CommandRiskDecision::HardDeny { .. }) => {
                    mismatches.push(format!(
                        "expected Harn hard denial for {:?}, got {decision:?}",
                        case.command
                    ));
                }
                "allow" if decision != CommandRiskDecision::Allow => {
                    mismatches.push(format!(
                        "expected Harn allow for {:?}, got {decision:?}",
                        case.command
                    ));
                }
                "hardDeny" | "allow" => {}
                other => panic!("unknown matrix expectation {other:?}"),
            }
        }
        assert!(
            mismatches.is_empty(),
            "Harn/Burin command-risk matrix mismatches:\n{}",
            mismatches.join("\n")
        );
    }

    #[test]
    fn argv_wrapper_reaches_harn_floor_without_lossy_joining() {
        let argv = vec![
            "sh".to_string(),
            "-c".to_string(),
            "git reset --hard".to_string(),
        ];
        let decision = scan_argv_command(&argv, &["/home/dev/project"]);
        let reason = decision
            .hard_denial_reason()
            .expect("Harn floor must hard-deny canonical sh -c argv");
        assert!(
            reason.contains("Harn command-risk scanner"),
            "liveness receipt must identify the scanner: {reason}"
        );
    }

    #[test]
    fn direct_shell_and_agent_argv_paths_agree_on_catastrophic_commands() {
        let roots = ["/home/dev/project"];
        for command in ["git reset --hard", "rm -rf ./*", "rm -rf /"] {
            let argv = vec!["sh".to_string(), "-c".to_string(), command.to_string()];
            assert_eq!(
                scan_shell_command(command, &roots),
                scan_argv_command(&argv, &roots),
                "direct ! and agent permission projections diverged for {command:?}"
            );
        }
    }

    #[test]
    fn destructive_label_is_never_projected_as_approvable() {
        let result = json!({
            "risk_labels": ["destructive"],
            "recommended_action": "require_approval",
            "rationale": "mutation proves Burin owns the hard-deny projection"
        });
        assert!(
            matches!(
                decision_from_scan(&result),
                CommandRiskDecision::HardDeny { .. }
            ),
            "a destructive Harn class must remain a hard denial even if an action field regresses"
        );
    }
}

#[cfg(test)]
mod discard_vocabulary {
    use super::*;

    const ROOTS: [&str; 1] = ["/home/dev/project"];

    fn verdict(command: &str) -> CommandRiskDecision {
        scan_shell_command(command, &ROOTS)
    }

    /// `git stash` is allowed on purpose, per this module's header: stashing
    /// moves work aside rather than destroying it, and `git stash list` gets it
    /// back. A denial there would block a normal workflow without preventing a
    /// loss.
    #[test]
    fn stashing_is_allowed_because_it_is_recoverable() {
        for command in ["git stash", "git stash push -u"] {
            assert_eq!(verdict(command), CommandRiskDecision::Allow, "{command}");
        }
    }

    #[test]
    fn hard_reset_is_denied() {
        assert!(
            verdict("git reset --hard").hard_denial_reason().is_some(),
            "git reset --hard destroys uncommitted work irrecoverably"
        );
    }

    /// Discarding uncommitted work is approvable, not floor-denied. Harn
    /// labels these `git_discards_worktree` and the run policy requires
    /// approval for that label, while `git reset --hard` above stays on the
    /// never-approvable floor. A scoped `git checkout -- file` is a routine way
    /// to drop one's own edit, so the floor would block a normal workflow.
    #[test]
    fn worktree_discards_need_approval_rather_than_the_floor() {
        for command in [
            "git checkout -- .",
            "git checkout .",
            "git checkout -- src/main.rs",
            "git restore .",
            "git restore --worktree .",
            "git restore --staged --worktree .",
            "git restore --source=HEAD --worktree .",
            "git checkout -f main",
            "git switch -f main",
            "git switch --discard-changes main",
        ] {
            assert_eq!(
                verdict(command),
                CommandRiskDecision::Allow,
                "{command}: a worktree discard moved onto the floor; update \
                 this test and say so in the changelog"
            );
        }
    }
}
