//! Shared local permission-policy commands for the Rust TUI surfaces.
//!
//! `burin headless permissions|approvals` and interactive `/permissions` /
//! `/approvals` both operate on the same local policy documents. Keeping that
//! logic here avoids coupling the app crate to the headless crate. Semantic
//! evaluation is supplied by the Harn-linked engine.

mod authority;
mod local;
mod sha256;

pub use authority::{approval_rule_authority, ApprovalRuleAuthority};
pub use sha256::sha256_hex;

pub mod permission_policy;

pub use local::{
    build_effective_policy_without_path_approval_memory,
    build_effective_policy_without_path_approval_memory_from_paths, discover_worktree_trust,
    grant_derived_workspace_trust, path_approval_is_remembered,
    path_approval_is_remembered_from_paths, remember_path_approval, run_approvals,
    run_permissions_with_evaluator, run_trust, session_command_rule, trust_state_sentence,
    workspace_is_untrusted_read_only, workspace_trust_pending, PermissionEvaluator,
    READ_ONLY_UNTIL_TRUSTED,
};

/// The shared environment lock, so these tests exclude every other
/// environment-mutating test in this binary rather than only each other.
#[cfg(test)]
pub(crate) use burin_tui_util::test_env::lock as test_env_lock;

/// Generic action + trailing args for local permission commands.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ActionArgs {
    /// The action verb. Handlers apply their own default when absent.
    pub action: Option<String>,
    /// Remaining arguments for the action.
    pub rest: Vec<String>,
}

impl ActionArgs {
    /// Build an action argument set from an optional action and trailing args.
    pub fn new(action: Option<String>, rest: Vec<String>) -> Self {
        Self { action, rest }
    }

    /// Split a slash-command tail where the first token is the action.
    pub fn from_tokens(tokens: &[String]) -> Self {
        match tokens.split_first() {
            Some((action, rest)) => Self {
                action: Some(action.clone()),
                rest: rest.to_vec(),
            },
            None => Self::default(),
        }
    }
}
