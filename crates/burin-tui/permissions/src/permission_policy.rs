//! Burin-owned permission-policy persistence and approval presentation.
//!
//! This leaf crate parses, merges, mutates, and renders policy documents stored
//! under the workspace and user `.burin` directories. It intentionally has no
//! Harn dependency: the linked engine projects these typed documents into
//! Harn's canonical evaluator and injects the resulting decision.
//!
//! Workspace trust is keyed by the realpath-derived `sha256:<hex>` identifier.
//! JSON is parsed defensively and serialized in the stable on-disk shape.

include!("permission_policy/model.rs");
include!("permission_policy/approval_ladder.rs");
include!("permission_policy/paths.rs");
include!("permission_policy/trust.rs");
include!("permission_policy/mutation.rs");
include!("permission_policy/transaction.rs");
include!("permission_policy/import.rs");
include!("permission_policy/builtin.rs");
include!("permission_policy/external_roots.rs");

pub mod folder_consent;
include!("permission_policy/tool_side_effects_generated.rs");

/// The kind and side-effect level `tool` declares in the pipelines' annotation
/// registry, which is what a live call of it carries into the evaluator. `None`
/// for a tool Burin does not declare (an MCP tool, a typo). An empty field means
/// the tool declares none.
pub fn declared_tool_side_effect(tool: &str) -> Option<(&'static str, &'static str)> {
    TOOL_SIDE_EFFECTS
        .iter()
        .find(|(name, _, _)| *name == tool)
        .map(|(_, kind, level)| (*kind, *level))
}
