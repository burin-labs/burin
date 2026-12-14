//! The permission policy this host projects into `runtime.pipeline_input`.
//!
//! bc#6486. Harn is the permission evaluator; this module is what gives it
//! something to evaluate. `agent-loop.harn` folds `input.approval_policy` into
//! its model policy when the key is a dict, and without it Harn runs an EMPTY
//! rule set: every tool resolves to its allow default, nothing ever reaches
//! `ask`, no `session/request_permission` is raised, and the user's deny rules
//! are silently inert on this surface.
//!
//! The Swift host has always projected this
//! (`Sources/BurinCore/Agent/AgentPipelineRunner.swift`); the Rust host never
//! did, which is the whole of bc#6486.

use burin_tui_permissions::permission_policy::{ApprovalMode, TrustLevel};
use serde_json::Value;

/// Build the policy document for one turn.
///
/// Callers read this fresh per turn, so a rule remembered mid-session applies
/// on the very next turn rather than at the next process start.
///
/// Path approval-memory rules are stripped deliberately: they store literal
/// paths, and Harn's matcher treats path strings as patterns, so a filename
/// containing glob metacharacters would widen the rule. Those stay a host-side
/// concern, consulted only after Harn's own answer comes back `ask`.
/// Emitted in Harn's WIRE shape, not the persisted one. Harn validates the
/// injected document strictly and fails the whole turn on a rule carrying
/// `source` or `created_at` (`agent_loop.approval_policy: invalid policy`),
/// which is what the persisted shape carries so the settings UI and approval
/// memory can round-trip.
///
/// `external_path_authority` is the resolved sandbox profile's answer to a
/// question the policy builder cannot see. That builder reads the project root,
/// the approval mode and the trust ledger, and none of those change when the
/// operator selects a profile that scopes no workspace paths, so the document
/// came back with `allow_external_paths` false and Harn refused every outside
/// path under `default_external_path` while the run's own receipt reported
/// operator authority on reads. Applying it HERE keeps the profile out of the
/// permissions crate, whose documents are also persisted and shared with the
/// settings UI: this is an invocation-scoped widening of the projection, not a
/// change to what the user has saved.
pub(crate) fn projected_approval_policy(
    project_root: &str,
    mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
    external_path_authority: bool,
    external_read_roots: &[String],
    trust_is_answerable: bool,
) -> Value {
    let mut document = burin_tui_permissions::build_effective_policy_without_path_approval_memory(
        project_root,
        mode,
        explicit_trust,
    );
    // Only ever widens, and only on a profile that already declared it. An
    // explicit `false` in the user's document means "I did not ask for this",
    // not "refuse what the profile granted", so there is nothing to preserve.
    if external_path_authority {
        document.allow_external_paths = Some(true);
    }
    // Invocation-scoped, and only where a person answers. The permissions
    // crate owns the rewrite and the reasoning; this decides whether it
    // applies here (bc#8953).
    if trust_is_answerable {
        burin_tui_permissions::permission_policy::raise_untrusted_workspace_to_ask(&mut document);
    }
    burin_tui_permissions::permission_policy::extend_external_read_roots(
        &mut document,
        external_read_roots,
    );
    document.to_harn_wire_json()
}
