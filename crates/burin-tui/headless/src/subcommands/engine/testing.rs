//! Test fixtures shared by the `engine` submodules.
//!
//! Cargo runs a crate's tests as threads in ONE process, so every test that
//! mutates a process-global `BURIN_*` variable must serialize against the same
//! mutex. This module used to declare that mutex, which made it one owner for
//! the `engine` tree and no owner at all for the rest of the crate: two sibling
//! modules had locks of their own, so tests holding different locks still ran
//! concurrently. [`EnvGuard`] now comes from `burin_tui_util::test_env`,
//! which owns the single lock for the whole binary.

use crate::cli::AgentArgs;
use crate::model_resolve::ResolvedModel;

pub(super) use burin_tui_util::test_env::EnvGuard;

/// A minimal valid `agent` invocation; tests override the one field under test.
pub(super) fn agent_args() -> AgentArgs {
    AgentArgs {
        session_inputs: None,
        command_policy: None,
        assistant: false,
        task: Some("test".to_string()),
        goal: None,
        goal_acceptance: None,
        verify_command: None,
        required_checks: Vec::new(),
        needs_link: None,
        receipt: None,
        review_prior_findings: None,
        model: None,
        mode: "agent".to_string(),
        approve: None,
        sandbox_profile: None,
        read_roots: Vec::new(),
        max_spend_usd: None,
        timeout: None,
        inactivity_timeout: None,
        no_web: false,
        smart_model: None,
        smart_provider: None,
        smart_tool_format: None,
        thinking: false,
        effort: None,
        dry_run: false,
        checkpoint: false,
        llm_mock: None,
        llm_mock_record: None,
        record_tape: None,
        branch_from: None,
        prompt_edits: None,
        live_after: None,
        require_tool_call_events: false,
        control_events: None,
        control_socket: None,
        exit_with_controller: false,
        ask_timeout: None,
        from_pr: None,
        from_issue: None,
        from_diff: None,
        review_pr: None,
        review_head_sha: None,
        review_base_rev: None,
        trigger_comment: None,
        pr_context_max_diff_bytes: burin_tui_util::github_pr_context::DEFAULT_MAX_DIFF_BYTES,
        rest: Vec::new(),
    }
}

/// The cheap primary an escalation ladder would start from.
pub(super) fn resolved_cheap_primary() -> ResolvedModel {
    ResolvedModel {
        provider: "fireworks".to_string(),
        model_id: "accounts/fireworks/models/gpt-oss-120b".to_string(),
        tool_format: None,
        context_window: Some(131_072),
        runtime_context_window: None,
        ..ResolvedModel::default()
    }
}

/// A route-agnostic resolved model for tests that only care about persistence.
pub(super) fn resolved_fixture() -> ResolvedModel {
    ResolvedModel {
        provider: "fixture".to_string(),
        model_id: "fixture-fast".to_string(),
        tool_format: None,
        context_window: None,
        runtime_context_window: None,
        ..ResolvedModel::default()
    }
}
