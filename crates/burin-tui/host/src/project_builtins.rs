//! `project.*` builtins: the gitignore-aware file index, MCP server config,
//! the resolved SKILL.md catalog, per-directory metadata, and the peer
//! presence / mailbox coordination ops.
//!
//! Split out of `lib.rs` (#6591).

use std::path::Path;

use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
use burin_tui_util::{mcp_config, skill_catalog};
use ignore::WalkBuilder;
use serde_json::{json, Map, Value};

use super::{
    directory_metadata, peer_message, presence_lease, unsupported_host_call, BurinHostResponder,
};

impl BurinHostResponder {
    pub(super) fn dispatch_project(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "file_index" => HostResponse::Ok(project_file_index(&self.project_root)),
            "mcp_config" => {
                match mcp_config::runtime_server_configs(&self.project_root.to_string_lossy()) {
                    Ok(servers) => HostResponse::Ok(Value::Array(servers)),
                    Err(error) => HostResponse::Ok(json!({ "error": error })),
                }
            }
            "skills" => {
                if !self.controls.project_skills_enabled() {
                    return HostResponse::Ok(json!([]));
                }
                HostResponse::Ok(self.project_skills_value())
            }
            // Per-directory metadata store. Revives the `build_gotchas`
            // learning loop on the eval surface: the pipeline round-trips
            // `host_metadata_get`/`host_metadata_set`, which were no-ops here
            // before (this arm fell through to the `Value::Null` catch-all).
            //
            // What a folder saved about itself counts once it is trusted.
            "metadata_get" if !self.workspace_is_trusted() => HostResponse::Ok(Value::Null),
            "metadata_get" => directory_metadata::respond_get(&self.project_root, args),
            "metadata_set" => directory_metadata::respond_set(&self.project_root, args),
            // Per-checkout live-presence coordination so two agents in ONE
            // working copy never silently clobber each other. The `op` arg
            // selects: `peers` (read-only scan), `claim` (scan + decide +
            // write my lease + auto-pivot to a worktree on overlap),
            // `heartbeat` (refresh my lease), `release` (clean shutdown).
            "peer_presence" => {
                let outcome = match presence_lease::dispatch(&self.project_root, args) {
                    Ok(outcome) => outcome,
                    Err(message) => {
                        return HostResponse::Err {
                            code: JSONRPC_INVALID_PARAMS,
                            message,
                        };
                    }
                };
                self.peer_coordination
                    .keep_claimed_lease_fresh(&self.project_root, args, &outcome);
                HostResponse::Ok(outcome)
            }
            // Per-recipient structured mailbox so two agents exchange addressed
            // coordination messages (the productized ndjson channel). The `op`
            // arg selects: `send` (deliver to a peer's inbox), `poll` (read +
            // remove my messages), `peek` (read without removing).
            "peer_message" => match peer_message::dispatch(&self.project_root, args) {
                Ok(value) => HostResponse::Ok(value),
                Err(message) => HostResponse::Err {
                    code: JSONRPC_INVALID_PARAMS,
                    message,
                },
            },
            _ => unsupported_host_call(&format!("project.{op}")),
        }
    }

    fn project_skills_value(&self) -> Value {
        let catalog = skill_catalog::skill_catalog(&self.project_root.to_string_lossy());
        let entries = catalog
            .entries
            .into_iter()
            .map(|entry| {
                let mut value = Map::new();
                value.insert("id".to_string(), Value::String(entry.id));
                value.insert("name".to_string(), Value::String(entry.name));
                value.insert("source".to_string(), Value::String(entry.source));
                value.insert(
                    "skill_file".to_string(),
                    Value::String(entry.skill_file.to_string_lossy().into_owned()),
                );
                if let Some(dir) = entry.skill_file.parent() {
                    value.insert(
                        "skill_dir".to_string(),
                        Value::String(dir.to_string_lossy().into_owned()),
                    );
                }
                value.insert("description".to_string(), Value::String(entry.description));
                value.insert("body".to_string(), Value::String(entry.body));
                if let Some(license) = entry.license {
                    value.insert("license".to_string(), Value::String(license));
                }
                if !entry.compatibility.is_empty() {
                    value.insert(
                        "compatibility".to_string(),
                        Value::Array(entry.compatibility.into_iter().map(Value::String).collect()),
                    );
                }
                if !entry.metadata.is_empty() {
                    value.insert("metadata".to_string(), Value::Object(entry.metadata));
                }
                value.insert(
                    "user_invocable".to_string(),
                    Value::Bool(entry.user_invocable),
                );
                value.insert(
                    "disable_model_invocation".to_string(),
                    Value::Bool(entry.disable_model_invocation),
                );
                value.insert(
                    "allowed_tools".to_string(),
                    Value::Array(entry.allowed_tools.into_iter().map(Value::String).collect()),
                );
                if !entry.paths.is_empty() {
                    value.insert(
                        "paths".to_string(),
                        Value::Array(entry.paths.into_iter().map(Value::String).collect()),
                    );
                }
                // MCP-binding frontmatter: the pipeline host adapter
                // (`lib/host/adapter.harn`) forwards `mcp` / `requires_mcp`
                // into Harn's `skill_define`, so an activated SKILL.md can make
                // a configured MCP server's tools available to the agent turn.
                // Only emit non-empty arrays to keep the payload lean and avoid
                // asserting a binding a skill did not declare.
                if !entry.mcp.is_empty() {
                    value.insert(
                        "mcp".to_string(),
                        Value::Array(entry.mcp.into_iter().map(Value::String).collect()),
                    );
                }
                if !entry.requires_mcp.is_empty() {
                    value.insert(
                        "requires_mcp".to_string(),
                        Value::Array(entry.requires_mcp.into_iter().map(Value::String).collect()),
                    );
                }
                if let Some(when_to_use) = entry.when_to_use {
                    value.insert("when_to_use".to_string(), Value::String(when_to_use));
                }
                Value::Object(value)
            })
            .collect::<Vec<_>>();
        Value::Array(entries)
    }
}

fn project_file_index(project_root: &Path) -> Value {
    Value::Array(
        project_files(project_root)
            .into_iter()
            .map(|path| json!({ "path": path }))
            .collect(),
    )
}

/// Enumerate the live project with the same gitignore-aware walk policy as
/// harn-hostlib's workspace search: sorted, `/`-separated, project-relative
/// file paths. The pipeline's file index and the composer's `@` picker both
/// read this one list, so neither surface offers a file the other hides.
pub fn project_files(project_root: &Path) -> Vec<String> {
    let mut walker = WalkBuilder::new(project_root);
    walker
        .hidden(true)
        .ignore(true)
        .git_ignore(true)
        .git_global(true)
        .git_exclude(true)
        .require_git(false)
        .parents(true);

    let mut paths = walker
        .build()
        .filter_map(Result::ok)
        .filter(|entry| entry.file_type().is_some_and(|kind| kind.is_file()))
        .filter_map(|entry| {
            let relative = entry.path().strip_prefix(project_root).ok()?;
            let normalized = relative
                .components()
                .map(|component| component.as_os_str().to_string_lossy())
                .collect::<Vec<_>>()
                .join("/");
            (!normalized.is_empty()).then_some(normalized)
        })
        .collect::<Vec<_>>();
    paths.sort();
    paths.dedup();
    paths
}
