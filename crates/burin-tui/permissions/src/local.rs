//! Local-subsystem command handlers — `permissions` and `approvals` (#1379).
//!
//! These handlers own local permission-policy persistence and presentation.
//! Rule evaluation is injected by the Harn-linked engine, so interactive and
//! headless surfaces cannot fall back to a parallel local matcher.

mod explain;
mod read_root;

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use std::path::{Component, Path, PathBuf};

use crate::permission_policy as policy;
use crate::permission_policy::{
    ApprovalMemoryEntry, ApprovalMode, Evaluation, Layer, PolicyRequest, Rule, RuleMatch,
    TrustLevel, DEFAULT_INTERACTIVE_APPROVAL_MODE,
};
use crate::ActionArgs;
use burin_tui_util::timestamp::{iso_from_millis, now_iso, parse_iso_millis};
use explain::permissions_explain;
use read_root::{permissions_add_read_root, permissions_remove_read_root};

pub type PermissionEvaluator = fn(&policy::PolicyDocument, &PolicyRequest) -> Evaluation;

/// Build a `[usage]`-tagged error (runner maps to exit code 2).
fn usage_err(message: &str) -> anyhow::Error {
    anyhow!("[usage] {message}")
}

/// Grant trust to a worktree Burin just created from a trusted checkout.
///
/// The public entry point for bc#6598: `permission_policy` owns whether the
/// grant is allowed, this supplies the clock, and the caller supplies only what
/// it knows — which directory it made, from where, and doing what.
///
/// The outcome is returned rather than swallowed. A refusal means the agent is
/// about to be relocated somewhere read-only, which the caller has to be able
/// to say out loud.
pub fn grant_derived_workspace_trust(
    project_root: &str,
    parent_root: &str,
    operation: &str,
) -> Result<Value> {
    policy::record_derived_workspace_trust(
        project_root,
        policy::DerivedTrust {
            parent_root,
            operation,
        },
        &now_iso(),
    )
}

/// Discover user-created linked worktrees at the session boundary and record
/// inherited trust once, before the first permission evaluation.
pub fn discover_worktree_trust(project_root: &str) -> Result<Option<Value>> {
    policy::record_discovered_worktree_trust(project_root, &now_iso())
}

/// Return whether a serialized ACP path is absolute in POSIX or Windows
/// syntax, independent of the client host validating it.
fn is_absolute_path_syntax(path: &str) -> bool {
    let normalized = path.replace('\\', "/");
    if normalized.starts_with('/') {
        return true;
    }
    let bytes = normalized.as_bytes();
    bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'/'
}

/// The rule "Allow for this session" holds for one exact command: the literal
/// matcher the IDE captures for the same choice. It is never written to disk.
pub fn session_command_rule(tool_name: &str, command: &str) -> Rule {
    let rule_match = RuleMatch::for_tool_command(tool_name, command);
    Rule {
        id: policy::stable_rule_id(policy::Action::Allow, &rule_match),
        action: policy::Action::Allow,
        r#match: rule_match,
        reason: Some("Allowed for this session".to_string()),
        source: Some("burin-approval-memory".to_string()),
        created_at: None,
        approval_memory_family: None,
    }
}

/// Persist an in-flow path-scoped approval in the same user policy document
/// `/approvals` lists and revokes. ACP locations are authoritative; callers
/// must not fall back to a tool-wide rule when the list is empty.
pub fn remember_path_approval(
    project_root: &str,
    tool_name: &str,
    locations: &[String],
) -> Result<Rule> {
    if tool_name.is_empty() || locations.is_empty() {
        return Err(anyhow!(
            "a remembered approval requires a tool and at least one ACP location"
        ));
    }
    if locations.iter().any(|path| !is_absolute_path_syntax(path)) {
        return Err(anyhow!(
            "a remembered approval requires absolute ACP locations"
        ));
    }
    let family = worktree_family(project_root);
    let mut paths = locations
        .iter()
        .filter(|path| !path.is_empty())
        .map(|path| {
            if family.is_some() {
                root_relative_location(project_root, path).ok_or_else(|| {
                    anyhow!("a remembered approval must name a path inside its worktree root without traversal")
                })
            } else {
                // Non-Git workspaces keep their existing, directory-local
                // literal approval semantics.
                Ok(path.clone())
            }
        })
        .collect::<Result<Vec<_>>>()?;
    paths.sort();
    paths.dedup();
    if paths.is_empty() {
        return Err(anyhow!(
            "a remembered approval requires a non-empty ACP location"
        ));
    }

    let rule_match = RuleMatch::for_tool_paths(tool_name, paths);
    let base_id = policy::stable_rule_id(policy::Action::Allow, &rule_match);
    let id = family.as_ref().map_or_else(
        || base_id.clone(),
        |identity| {
            let digest = crate::sha256::sha256_hex(format!("{identity}:{base_id}").as_bytes());
            format!("allow-{}", &digest[..16])
        },
    );
    let rule = Rule {
        id,
        action: policy::Action::Allow,
        r#match: rule_match,
        reason: Some("Approved in the interactive tool-call flow".to_string()),
        source: Some("burin-approval-memory".to_string()),
        created_at: None,
        approval_memory_family: family,
    };
    policy::add_policy_rule(
        project_root,
        Layer::User,
        rule.clone(),
        &now_iso(),
        None,
        policy::PolicyMutation::ApprovalRemember,
    )?;
    Ok(rule)
}

/// Check only the literal `(tool, ACP location)` rules written by
/// [`remember_path_approval`]. This is deliberately not a second policy
/// evaluator: user-authored glob rules continue through Harn's canonical
/// engine, while in-flow memory retains exact-path semantics even when a file
/// name contains glob metacharacters.
pub fn path_approval_is_remembered(project_root: &str, tool_name: &str, location: &str) -> bool {
    path_approval_is_remembered_from_paths(
        project_root,
        tool_name,
        location,
        &policy::PolicyFilePaths::from_host(),
    )
}

pub fn path_approval_is_remembered_from_paths(
    project_root: &str,
    tool_name: &str,
    location: &str,
    paths: &policy::PolicyFilePaths,
) -> bool {
    let family = worktree_family(project_root);
    let relative = family
        .as_ref()
        .and_then(|_| root_relative_location(project_root, location));
    policy::list_approval_memory_rules_from_paths(project_root, None, paths)
        .unwrap_or_default()
        .into_iter()
        .filter(|entry| {
            entry.layer == Layer::User
                && entry.rule.source.as_deref() == Some("burin-approval-memory")
                && entry.rule.action == policy::Action::Allow
        })
        .any(|entry| {
            if entry.rule.r#match.field_names() != ["tool", "path"] {
                return false;
            }
            match &entry.rule.approval_memory_family {
                Some(approved_family) => {
                    family.as_ref() == Some(approved_family)
                        && relative.as_ref().is_some_and(|path| {
                            entry
                                .rule
                                .r#match
                                .matches_literal_tool_path(tool_name, path)
                        })
                }
                None => entry
                    .rule
                    .r#match
                    .matches_literal_tool_path(tool_name, location),
            }
        })
}

/// Worktrees of one repository share the same canonical Git common directory.
/// A non-Git workspace has no portable family and retains absolute approvals.
fn worktree_family(project_root: &str) -> Option<String> {
    let root = std::fs::canonicalize(project_root).ok()?;
    let output = burin_tui_util::project_git::project_git(&root)
        .args(["rev-parse", "--show-toplevel", "--git-common-dir"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8(output.stdout).ok()?;
    let mut lines = stdout.lines();
    let top = std::fs::canonicalize(lines.next()?).ok()?;
    if top != root {
        return None;
    }
    let common = PathBuf::from(lines.next()?);
    let common = if common.is_absolute() {
        common
    } else {
        root.join(common)
    };
    let common = std::fs::canonicalize(common).ok()?;
    Some(format!(
        "sha256:{}",
        crate::sha256::sha256_hex(common.to_string_lossy().as_bytes())
    ))
}

/// Resolve symlinks through the last existing ancestor, including a symlink
/// at the final component. The unresolved suffix is safe only without dot
/// components, and the resulting path must remain inside the current root.
fn root_relative_location(project_root: &str, location: &str) -> Option<String> {
    let root = std::fs::canonicalize(project_root).ok()?;
    let path = Path::new(location);
    if !path.is_absolute()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir | Component::CurDir))
    {
        return None;
    }
    let mut existing = path;
    let mut suffix = Vec::new();
    loop {
        match std::fs::symlink_metadata(existing) {
            Ok(_) => break,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                suffix.push(existing.file_name()?.to_os_string());
                existing = existing.parent()?;
            }
            Err(_) => return None,
        }
    }
    let mut resolved = std::fs::canonicalize(existing).ok()?;
    for part in suffix.iter().rev() {
        resolved.push(part);
    }
    let relative = resolved.strip_prefix(root).ok()?;
    if relative.as_os_str().is_empty() {
        return None;
    }
    Some(relative.to_string_lossy().into_owned())
}

/// Build the canonical policy without Burin-authored path memory. Those rules
/// use literal paths, whereas the Harn policy language treats path strings as
/// patterns; evaluating them there could widen a filename containing glob
/// metacharacters. Callers evaluate this policy first, then consult
/// [`path_approval_is_remembered`] only when Harn's result is `ask`.
pub fn build_effective_policy_without_path_approval_memory(
    project_root: &str,
    approval_mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
) -> policy::PolicyDocument {
    build_effective_policy_without_path_approval_memory_from_paths(
        project_root,
        approval_mode,
        explicit_trust,
        &policy::PolicyFilePaths::from_host(),
    )
}

pub fn build_effective_policy_without_path_approval_memory_from_paths(
    project_root: &str,
    approval_mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
    paths: &policy::PolicyFilePaths,
) -> policy::PolicyDocument {
    let mut document = policy::build_effective_policy_from_paths(
        project_root,
        approval_mode,
        explicit_trust,
        paths,
    );
    document
        .rules
        .retain(|rule| rule.source.as_deref() != Some("burin-approval-memory"));
    document
}

// ---- permissions ------------------------------------------------------------

/// `permissions list|add|remove|explain|validate|trust|import-opencode`.
///
/// `explicit_trust` is the caller's workspace-trust posture, and it is the same
/// argument the agent surface passes to `build_effective_policy` (bc#7536).
/// Before it existed, `explain` and `list` hard-coded `None` while `agent`
/// passed `--trust-workspace`, so the two surfaces evaluated different policy
/// documents: every probe against a fresh, unrecorded workspace answered
/// `deny` / `workspace-untrusted-read-only` no matter what the agent could
/// actually do. A pre-trial canary reading that answer reports refusal on
/// allowed and refused runs alike, which is a directional false positive and
/// establishes nothing.
///
/// `None` means "resolve from the trust ledger", which is what the interactive
/// surface wants; `Some(TrustLevel::Trusted)` is the non-interactive
/// acknowledgement `--trust-workspace` carries.
pub fn run_permissions_with_evaluator(
    project_root: &str,
    args: &ActionArgs,
    evaluator: PermissionEvaluator,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    let command = args.action.as_deref().unwrap_or("list");
    // `explain` reads the effective data-only overlay without loading the
    // checkout's policy file. Keep that read-only diagnostic available; every
    // management verb can read or mutate the checkout and is refused.
    if command != "explain" {
        require_operator_workspace_for_policy_management()?;
    }
    let rest = &args.rest;
    // Reassemble the full argv (action + rest) for the flag scanners, matching
    // the TS `runPermissionsCommand(args)` where `args[0]` is the command.
    let full: Vec<String> = std::iter::once(command.to_string())
        .chain(rest.iter().cloned())
        .collect();
    match command {
        "list" => {
            let layer = layer_arg(&full)
                .map(LayerArg::Layer)
                .unwrap_or(LayerArg::Effective);
            permissions_list(
                project_root,
                layer,
                approval_mode_arg(&full),
                explicit_trust,
            )
        }
        "add" => permissions_add(project_root, rest),
        "remove" | "rm" => permissions_remove(project_root, rest),
        "explain" => permissions_explain(
            project_root,
            rest,
            approval_mode_arg(&full),
            evaluator,
            explicit_trust,
        ),
        "validate" => permissions_validate(project_root),
        "trust" => permissions_trust(project_root, rest),
        "import-opencode" => permissions_import_opencode(project_root, rest),
        "add-read-root" => permissions_add_read_root(project_root, rest),
        "remove-read-root" => permissions_remove_read_root(project_root, rest),
        _ => Ok(json!({
            "usage":
                "permissions list|add|remove|explain|validate|trust|import-opencode [--layer user|workspace] | add-read-root|remove-read-root <dir>",
        })),
    }
}

enum LayerArg {
    Effective,
    Layer(Layer),
}

fn permissions_list(
    project_root: &str,
    layer: LayerArg,
    mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    match layer {
        LayerArg::Effective => {
            let doc = policy::build_effective_policy(project_root, mode, explicit_trust);
            Ok(json!({
                "layer": "effective",
                "approval_mode": mode.as_str(),
                "policy": doc.to_json(),
                "summary": policy::policy_summary(&doc),
            }))
        }
        LayerArg::Layer(layer) => {
            let path = policy::path_for_layer(project_root, layer);
            let doc = policy::load_policy_document(&path).into_document()?;
            Ok(json!({
                "layer": layer.as_str(),
                "path": path.to_string_lossy(),
                "policy": doc.to_json(),
                "summary": policy::policy_summary(&doc),
            }))
        }
    }
}

/// `permissions trust [--revoke|--forget|--show]`.
///
/// The escape hatch from an untrusted workspace. The guard's denial tells the
/// user to trust the folder, so a surface that enforces the guard has to offer a
/// way to do it — before bc#6486 the terminal app enforced nothing, and only the
/// macOS IDE could ever write this ledger.
fn permissions_trust(project_root: &str, args: &[String]) -> Result<Value> {
    let flag = |name: &str| args.iter().any(|arg| arg == name);
    if flag("--show") || flag("--list") {
        return Ok(policy::list_workspace_trust());
    }
    let decision = match (flag("--revoke") || flag("--untrust"), flag("--forget")) {
        (true, true) => {
            return Err(usage_err(
                "permissions trust takes at most one of --revoke or --forget",
            ))
        }
        (true, false) => policy::TrustDecision::Distrust,
        (false, true) => policy::TrustDecision::Forget,
        (false, false) => policy::TrustDecision::Trust,
    };
    let result = policy::record_workspace_trust(project_root, decision, &now_iso())?;
    // Deliberately ledger-only, with no `explicit_trust` overlay: this summary
    // reports what the decision just written bought, and an invocation-scoped
    // acknowledgement would mask a `--revoke` the operator asked for.
    let effective = policy::build_effective_policy(
        project_root,
        policy::DEFAULT_INTERACTIVE_APPROVAL_MODE,
        None,
    );
    // Say what the decision bought, not just that it was recorded: the reason a
    // user runs this is that something was denied.
    Ok(json!({
        "trust": result,
        "summary": policy::policy_summary(&effective),
    }))
}

/// Whether workspace trust holds the agent read-only in `project_root`.
///
/// Answered by the builtin trust overlay, which owns the decision. The approval
/// mode is deliberately not a parameter: the overlay is mode-independent, and
/// taking one here would imply an influence it does not have.
pub fn workspace_is_untrusted_read_only(project_root: &str) -> bool {
    policy::workspace_trust_denies_mutations(project_root, None)
}

/// Whether the folder still awaits its first trust answer: read-only, and no
/// decision recorded for this exact path.
pub fn workspace_trust_pending(project_root: &str) -> bool {
    workspace_is_untrusted_read_only(project_root)
        && !policy::workspace_trust_recorded(project_root)
}

/// `/trust [status|revoke|forget]` in plain product vocabulary.
///
/// The same ledger write as `permissions trust`, said the way the denial that
/// sends a user here is said. Trust is keyed by exact path; a linked worktree
/// may gain its own recorded entry at open time, and this command can revoke it.
///
/// The reported outcome is read back out of the rebuilt effective policy rather
/// than assumed from the write succeeding: what the user needs to know is
/// whether the agent can write now, not whether a file changed.
pub fn run_trust(project_root: &str, args: &ActionArgs) -> Result<String> {
    let action = args.action.as_deref().unwrap_or("grant");
    let decision = match action {
        "grant" | "on" | "allow" => Some(policy::TrustDecision::Trust),
        "revoke" | "off" | "untrust" | "distrust" => Some(policy::TrustDecision::Distrust),
        "forget" | "reset" => Some(policy::TrustDecision::Forget),
        "status" | "show" => None,
        other => {
            return Err(usage_err(&format!(
                "/trust does not take {other}. Usage: /trust [status|revoke|forget]"
            )))
        }
    };
    if let Some(decision) = decision {
        policy::record_workspace_trust(project_root, decision, &now_iso())?;
    }
    let read_only = workspace_is_untrusted_read_only(project_root);
    Ok(trust_state_sentence(project_root, read_only))
}

/// What a folder that isn't trusted may and may not do. Both apps show this text.
pub const READ_ONLY_UNTIL_TRUSTED: &str = "Until you trust it, Burin can read and search it, but doesn't map the project, run anything from it or take instructions from it. Its .env, model settings and skills are not used.";

/// One sentence for "can the agent change anything here", used by `/trust` and
/// by the session-open banner so both surfaces say the same thing.
pub fn trust_state_sentence(project_root: &str, read_only: bool) -> String {
    if read_only {
        format!("{project_root} is read-only. {READ_ONLY_UNTIL_TRUSTED} Run /trust to change that.")
    } else {
        format!("{project_root} is trusted — the agent can edit files and run commands here.")
    }
}

fn permissions_add(project_root: &str, args: &[String]) -> Result<Value> {
    let parsed = policy::parse_add_args(args);
    let Some(action) = parsed.action else {
        return Err(usage_err("permissions add requires allow|ask|deny"));
    };
    if parsed.r#match.is_empty() {
        return Err(usage_err(
            "permissions add requires at least one matcher such as --tool, --path, or --command",
        ));
    }
    let id = parsed
        .id
        .clone()
        .unwrap_or_else(|| policy::stable_rule_id(action, &parsed.r#match));
    let rule = Rule {
        id: id.clone(),
        action,
        r#match: parsed.r#match.clone(),
        reason: parsed.reason.clone(),
        source: Some("tui-command".to_string()),
        created_at: None,
        approval_memory_family: None,
    };
    let doc = policy::add_policy_rule(
        project_root,
        parsed.layer,
        rule.clone(),
        &now_iso(),
        None,
        policy::PolicyMutation::RuleAdd,
    )?;
    Ok(json!({
        "layer": parsed.layer.as_str(),
        "path": policy::path_for_layer(project_root, parsed.layer).to_string_lossy(),
        "rule": rule_json(&rule),
        "policy": doc.to_json(),
    }))
}

fn permissions_remove(project_root: &str, args: &[String]) -> Result<Value> {
    let id = args.iter().find(|arg| !arg.starts_with("--"));
    let Some(id) = id else {
        return Err(usage_err("permissions remove requires a rule id"));
    };
    let layer = layer_arg(args).unwrap_or(Layer::Workspace);
    let doc = policy::remove_policy_rule(
        project_root,
        layer,
        id,
        None,
        policy::PolicyMutation::RuleRemove,
    )?;
    Ok(json!({
        "layer": layer.as_str(),
        "path": policy::path_for_layer(project_root, layer).to_string_lossy(),
        "removed": id,
        "policy": doc.to_json(),
    }))
}

fn permissions_validate(project_root: &str) -> Result<Value> {
    let user_path = policy::user_policy_path();
    let workspace_path = policy::workspace_policy_path(project_root);
    let results = [
        ("user", policy::load_policy_document(&user_path)),
        ("workspace", policy::load_policy_document(&workspace_path)),
    ];
    let diagnostics = results
        .iter()
        .filter_map(|(layer, result)| match result {
            policy::PolicyLoadResult::Invalid(diagnostic) => Some(json!({
                "layer": layer,
                "path": diagnostic.path.to_string_lossy(),
                "error": diagnostic.problem,
            })),
            _ => None,
        })
        .collect::<Vec<_>>();
    let rule_count = |result: &policy::PolicyLoadResult| match result {
        policy::PolicyLoadResult::Valid { document, .. } => document.rules.len(),
        _ => 0,
    };
    // A hand-edited root the effective policy drops is honored by no gate.
    // Say so here, or its absence reads as a grant that is working.
    let ignored_external_roots = match &results[0].1 {
        policy::PolicyLoadResult::Valid { document, .. } => {
            policy::partition_external_roots(document.external_roots.as_deref().unwrap_or_default())
                .1
                .into_iter()
                .map(|rejected| json!({ "root": rejected.root, "problem": rejected.problem }))
                .collect::<Vec<_>>()
        }
        _ => Vec::new(),
    };
    Ok(json!({
        "valid": diagnostics.is_empty(),
        "ignored_external_roots": ignored_external_roots,
        "user_rules": rule_count(&results[0].1),
        "workspace_rules": rule_count(&results[1].1),
        "workspace_path": workspace_path.to_string_lossy(),
        "diagnostics": diagnostics,
    }))
}

fn permissions_import_opencode(project_root: &str, args: &[String]) -> Result<Value> {
    let dry_run = args.iter().any(|a| a == "--dry-run");
    let layer = layer_arg(args).unwrap_or(Layer::Workspace);
    let path_arg = value_after(args, "--path");
    let source_path = match path_arg {
        Some(p) => resolve_relative(project_root, &p),
        None => resolve_relative(project_root, ".opencode.json"),
    };
    let raw_text = std::fs::read_to_string(&source_path)
        .map_err(|e| anyhow!("failed to read {}: {e}", source_path.to_string_lossy()))?;
    let raw: Value = serde_json::from_str(&raw_text)
        .map_err(|e| anyhow!("invalid JSON in {}: {e}", source_path.to_string_lossy()))?;
    let doc = policy::import_opencode(&raw);
    let dest = policy::path_for_layer(project_root, layer);
    if !dry_run {
        policy::replace_policy_document(
            project_root,
            layer,
            &doc,
            None,
            policy::PolicyMutation::LayerImport,
        )?;
    }
    Ok(json!({
        "dry_run": dry_run,
        "layer": layer.as_str(),
        "source_path": source_path.to_string_lossy(),
        "destination_path": dest.to_string_lossy(),
        "policy": doc.to_json(),
        "summary": policy::policy_summary(&doc),
    }))
}

// ---- approvals --------------------------------------------------------------

/// `approvals list|revoke <id>`.
pub fn run_approvals(project_root: &str, args: &ActionArgs) -> Result<Value> {
    require_operator_workspace_for_policy_management()?;
    let paths = approvals_paths(project_root);
    let command = args.action.as_deref().unwrap_or("list");
    match command {
        "list" | "ls" => {
            let entries = policy::list_approval_memory_rules(project_root, None)?;
            Ok(json!({
                "command": "list",
                "paths": paths,
                "entries": entries_json(&entries),
                "summary": format_approval_entries(&entries, &paths),
            }))
        }
        "revoke" | "remove" | "rm" => {
            let id = args.rest.iter().find(|value| !value.starts_with("--"));
            let Some(id) = id else {
                return Err(usage_err(
                    "approvals revoke requires a rule id (see /approvals list)",
                ));
            };
            let Some(removed) = policy::revoke_approval_memory_rule(project_root, id, None)? else {
                return Err(anyhow!("No remembered approval with id {id}"));
            };
            let entries = policy::list_approval_memory_rules(project_root, None)?;
            let mut summary = vec![format!(
                "Revoked {} ({}). Next matching tool call will prompt again.",
                removed.rule.id,
                removed.layer.as_str()
            )];
            summary.extend(format_approval_entries(&entries, &paths));
            Ok(json!({
                "command": "revoke",
                "paths": paths,
                "removed": entry_json(&removed),
                "entries": entries_json(&entries),
                "summary": summary,
            }))
        }
        _ => {
            let mut summary = vec![
                "Usage: approvals list".to_string(),
                "       approvals revoke <id>".to_string(),
            ];
            summary.extend(approvals_path_summary(&paths));
            Ok(json!({
                "command": "help",
                "paths": paths,
                "usage": "approvals list | approvals revoke <id>",
                "summary": summary,
            }))
        }
    }
}

/// Permission management is an operator action over policy files and the
/// checkout. A data-only invocation cannot read or rewrite those files,
/// regardless of which subcommand or caller reaches this entrypoint.
fn require_operator_workspace_for_policy_management() -> Result<()> {
    if !burin_tui_util::workspace_authority::WorkspaceAuthority::current().reads_project_config() {
        return Err(usage_err(
            "permission management is unavailable when the workspace is read as data",
        ));
    }
    Ok(())
}

fn approvals_paths(project_root: &str) -> Value {
    json!({
        "user": policy::user_policy_path().to_string_lossy(),
        "workspace": policy::workspace_policy_path(project_root).to_string_lossy(),
    })
}

fn approvals_path_summary(paths: &Value) -> Vec<String> {
    let workspace = paths["workspace"].as_str().unwrap_or_default();
    let user = paths["user"].as_str().unwrap_or_default();
    vec![
        format!("Workspace policy: {workspace}"),
        format!("User policy:      {user}"),
        "(delete a file or run /approvals revoke <id> to clear remembered approvals)".to_string(),
    ]
}

fn format_approval_entries(entries: &[ApprovalMemoryEntry], paths: &Value) -> Vec<String> {
    if entries.is_empty() {
        let mut lines = vec!["No remembered approvals.".to_string()];
        lines.extend(approvals_path_summary(paths));
        return lines;
    }
    let mut lines: Vec<String> = entries.iter().map(format_approval_entry).collect();
    lines.push(String::new());
    lines.extend(approvals_path_summary(paths));
    lines
}

fn format_approval_entry(entry: &ApprovalMemoryEntry) -> String {
    let rule = &entry.rule;
    let predicate = policy::format_rule_match(&rule.r#match);
    let stamp = rule
        .created_at
        .as_deref()
        .map(format_timestamp)
        .unwrap_or_else(|| "unknown".to_string());
    let reason = rule
        .reason
        .as_ref()
        .map(|r| format!(" — {r}"))
        .unwrap_or_default();
    let scope = rule
        .approval_memory_family
        .as_ref()
        .map(|_| ", all worktrees of this repository")
        .unwrap_or_default();
    // `action.padEnd(5)`: pad the action string to width 5.
    let action = format!("{:<5}", rule.action.as_str());
    format!(
        "{}  {} {predicate} , {}, saved {stamp}{scope}{reason}",
        rule.id,
        action,
        entry.layer.as_str()
    )
}

/// Mirror the TS `formatTimestamp`: parse the ISO string, re-emit as
/// `YYYY-MM-DD HH:MM:SSZ` (drop milliseconds), or return the input verbatim
/// when it does not parse.
fn format_timestamp(value: &str) -> String {
    let Some(millis) = parse_iso_millis(value) else {
        return value.to_string();
    };
    // `new Date(parsed).toISOString()` -> `.replace("T", " ")` ->
    // `.replace(/\.\d{3}Z$/, "Z")`. iso_from_millis always emits exactly
    // three fractional digits + `Z`, so strip the trailing `.mmmZ` for `Z`.
    let iso = iso_from_millis(millis).replace('T', " ");
    match iso.rfind('.') {
        Some(dot) if iso.ends_with('Z') => format!("{}Z", &iso[..dot]),
        _ => iso,
    }
}

// ---- shared arg scanners ----------------------------------------------------

fn layer_arg(args: &[String]) -> Option<Layer> {
    value_after(args, "--layer").and_then(|raw| Layer::parse(&raw))
}

/// The mode `permissions list` / `permissions explain` reports under.
///
/// Defaults to the interactive default rather than `auto`. `auto` is the most
/// permissive rule set the product has, so an unflagged `explain` used to
/// report "allowed" for a tool the caller's actual session asks about: absence
/// read as the widest possible answer, in the one command a user runs to find
/// out why something was refused.
fn approval_mode_arg(args: &[String]) -> ApprovalMode {
    value_after(args, "--approval-mode")
        .map(|raw| ApprovalMode::parse(&raw))
        .unwrap_or(DEFAULT_INTERACTIVE_APPROVAL_MODE)
}

/// Resolve `path` relative to `project_root` (absolute paths pass through),
/// mirroring `resolve(projectRoot, pathArg)` in the TS surface.
fn resolve_relative(project_root: &str, path: &str) -> PathBuf {
    let candidate = PathBuf::from(path);
    if candidate.is_absolute() {
        candidate
    } else {
        PathBuf::from(project_root).join(candidate)
    }
}

fn value_after(args: &[String], flag: &str) -> Option<String> {
    let prefix = format!("{flag}=");
    if let Some(found) = args.iter().find(|a| a.starts_with(&prefix)) {
        return Some(found[prefix.len()..].to_string());
    }
    let index = args.iter().position(|a| a == flag)?;
    args.get(index + 1).cloned()
}

// ---- JSON shapers -----------------------------------------------------------

fn rule_json(rule: &Rule) -> Value {
    rule.to_json()
}

fn evaluation_json(eval: &Evaluation) -> Value {
    let evaluator = eval.receipt.get("type").cloned().unwrap_or(Value::Null);
    json!({
        "action": eval.action.as_str(),
        "reason": eval.reason,
        "rule": eval.rule.as_ref().map(rule_json),
        "evaluator": evaluator,
        "receipt": eval.receipt,
    })
}

#[cfg(test)]
fn run_permissions(project_root: &str, args: &ActionArgs) -> Result<Value> {
    run_permissions_with_evaluator(project_root, args, test_evaluator, None)
}

#[cfg(test)]
fn test_evaluator(policy: &policy::PolicyDocument, _request: &PolicyRequest) -> Evaluation {
    // Local-subsystem tests exercise persistence and presentation only. Picking
    // the fixture's last rule deliberately avoids reconstructing any Harn
    // matcher semantics in this crate.
    let selected = policy.rules.last();
    match selected {
        Some(selected) => Evaluation {
            action: selected.action,
            rule: Some(selected.clone()),
            reason: selected.reason.clone().unwrap_or_else(|| {
                format!("{} rule {} matched", selected.action.as_str(), selected.id)
            }),
            receipt: json!({"type": "test.permission_evaluator"}),
        },
        None => Evaluation {
            action: crate::permission_policy::Action::Allow,
            rule: None,
            reason: "test evaluator default".to_string(),
            receipt: json!({"type": "test.permission_evaluator"}),
        },
    }
}

fn entries_json(entries: &[ApprovalMemoryEntry]) -> Value {
    Value::Array(entries.iter().map(entry_json).collect())
}

fn entry_json(entry: &ApprovalMemoryEntry) -> Value {
    json!({
        "rule": rule_json(&entry.rule),
        "layer": entry.layer.as_str(),
        "path": entry.path.to_string_lossy(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn data_only_invocation_cannot_manage_or_read_workspace_policy() {
        let root = tempfile::tempdir().expect("temporary checkout");
        let project = root.path().to_str().expect("project path");
        let workspace_policy = policy::workspace_policy_path(project);
        std::fs::create_dir_all(workspace_policy.parent().unwrap()).expect("policy directory");
        std::fs::write(&workspace_policy, "not valid policy JSON").expect("poison policy file");

        let authority = burin_tui_util::test_env::EnvGuard::new(&[
            burin_tui_util::workspace_authority::WORKSPACE_AUTHORITY_ENV,
        ]);
        authority.set(
            burin_tui_util::workspace_authority::WORKSPACE_AUTHORITY_ENV,
            "data-only",
        );
        for args in [
            action("validate", &[]),
            action("list", &["--layer", "workspace"]),
            action("import-opencode", &[]),
        ] {
            let error = run_permissions(project, &args).expect_err("data-only permission command");
            assert!(
                error.to_string().contains("workspace is read as data"),
                "{error}"
            );
        }
        let approvals =
            run_approvals(project, &action("list", &[])).expect_err("data-only approval command");
        assert!(approvals.to_string().contains("workspace is read as data"));
        run_permissions(project, &action("explain", &["--tool", "dispatch"]))
            .expect("the effective data-only policy remains inspectable");

        drop(authority);
        let control = run_permissions(project, &action("validate", &[]))
            .expect("operator command must reach the poisoned policy file");
        assert_eq!(control["valid"], false, "{control}");
        assert!(
            control["diagnostics"].to_string().contains("invalid JSON"),
            "{control}"
        );
    }

    /// `permissions explain` is the command a user runs to find out why
    /// something was refused. Reporting under `auto` — the most permissive rule
    /// set in the product — made an unflagged run answer for a session nobody
    /// was in, and always in the widest direction.
    ///
    /// Falsifier: put `ApprovalMode::Auto` back and the first assertion fails.
    #[test]
    fn an_unflagged_explain_reports_under_the_interactive_default() {
        assert_eq!(
            approval_mode_arg(&[]),
            DEFAULT_INTERACTIVE_APPROVAL_MODE,
            "absence must not widen the reported rule set"
        );
        // An explicit flag still wins, including back to `auto`.
        assert_eq!(
            approval_mode_arg(&["--approval-mode".to_string(), "auto".to_string()]),
            ApprovalMode::Auto
        );
        assert_eq!(
            approval_mode_arg(&["--approval-mode".to_string(), "prompt".to_string()]),
            ApprovalMode::Prompt
        );
    }

    #[test]
    fn acp_absolute_path_validation_is_host_independent() {
        assert!(is_absolute_path_syntax("/workspace/src/lib.rs"));
        assert!(is_absolute_path_syntax(r"C:\workspace\src\lib.rs"));
        assert!(is_absolute_path_syntax(r"\\server\share\lib.rs"));
        assert!(!is_absolute_path_syntax("C:workspace/src/lib.rs"));
        assert!(!is_absolute_path_syntax("workspace/src/lib.rs"));
        assert!(!is_absolute_path_syntax(""));
    }

    pub(super) fn temp_project(label: &str) -> burin_tui_util::test_dir::TestDir {
        burin_tui_util::test_dir::TestDir::new(&format!("burin-headless-local-{label}-"))
    }

    /// Set up the test-only override env + a trusted workspace-trust record so
    /// the policy module writes into the temp tree, not the real `~/.burin`.
    /// A trusted-workspace environment: product test mode on, both policy
    /// documents redirected into the test's own home, and a trust ledger that
    /// already trusts `project`.
    pub(super) fn trusted_env(project: &std::path::Path) -> burin_tui_util::test_env::EnvGuard {
        let guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_PERMISSION_POLICY_USER_PATH",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        let home = project.join("home");
        std::fs::create_dir_all(&home).expect("mkdir home");
        guard.set("BURIN_TESTING", "1");
        guard.set(
            "BURIN_PERMISSION_POLICY_USER_PATH",
            home.join("permission.json"),
        );
        let trust_path = home.join("workspace-trust.json");
        guard.set("BURIN_WORKSPACE_TRUST_PATH", &trust_path);
        write_trusted(&trust_path, project);
        guard
    }

    fn write_trusted(trust_path: &std::path::Path, project: &std::path::Path) {
        // Mirror workspace-trust.ts: sha256 of the realpath'd project root.
        let normalized = std::fs::canonicalize(project)
            .unwrap_or_else(|_| project.to_path_buf())
            .to_string_lossy()
            .into_owned();
        let id = format!(
            "sha256:{}",
            crate::sha256::sha256_hex(normalized.as_bytes())
        );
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
        std::fs::create_dir_all(trust_path.parent().unwrap()).expect("mkdir trust");
        std::fs::write(trust_path, serde_json::to_string(&file).unwrap()).expect("write trust");
    }

    pub(super) fn action(verb: &str, rest: &[&str]) -> ActionArgs {
        ActionArgs {
            action: Some(verb.to_string()),
            rest: rest.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn add_explain_remove_validate_user_allow_rule() {
        let project = temp_project("add");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let added = run_permissions(
            &root,
            &action(
                "add",
                &[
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
            ),
        )
        .expect("add");
        assert_eq!(added["layer"], json!("user"));
        assert_eq!(added["rule"]["id"], json!("allow-read-src"));
        assert_eq!(added["rule"]["action"], json!("allow"));
        assert_eq!(added["rule"]["match"]["tool"], json!("read"));
        assert_eq!(added["rule"]["match"]["path"], json!("src/**"));

        let explained = run_permissions(
            &root,
            &action("explain", &["--tool", "read", "--path", "src/app.ts"]),
        )
        .expect("explain");
        assert_eq!(explained["decision"]["action"], json!("allow"));
        assert_eq!(explained["decision"]["reason"], json!("trusted reads"));

        let removed = run_permissions(
            &root,
            &action("remove", &["allow-read-src", "--layer", "user"]),
        )
        .expect("remove");
        assert_eq!(removed["removed"], json!("allow-read-src"));

        let validated = run_permissions(&root, &action("validate", &[])).expect("validate");
        assert_eq!(validated["valid"], json!(true));
        assert_eq!(validated["workspace_rules"], json!(0));
        assert_eq!(validated["user_rules"], json!(0));

        let _ = std::fs::remove_dir_all(&project);
    }

    /// The same environment as [`trusted_env`], except the trust ledger holds no
    /// entry for `project`, so the built-in `workspace-untrusted-read-only` deny
    /// is in the effective policy.
    pub(super) fn untrusted_env(project: &std::path::Path) -> burin_tui_util::test_env::EnvGuard {
        let guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_PERMISSION_POLICY_USER_PATH",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        let home = project.join("home");
        std::fs::create_dir_all(&home).expect("mkdir home");
        guard.set("BURIN_TESTING", "1");
        guard.set(
            "BURIN_PERMISSION_POLICY_USER_PATH",
            home.join("permission.json"),
        );
        let trust_path = home.join("workspace-trust.json");
        guard.set("BURIN_WORKSPACE_TRUST_PATH", &trust_path);
        std::fs::write(
            &trust_path,
            serde_json::to_string(&json!({ "version": 1, "entries": [] })).unwrap(),
        )
        .expect("write trust");
        guard
    }

    #[test]
    fn import_opencode_dry_run_does_not_write() {
        let project = temp_project("import");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();
        std::fs::write(
            project.join(".opencode.json"),
            serde_json::to_string(&json!({ "permissions": { "deny": ["**/.env*"] } })).unwrap(),
        )
        .expect("write opencode");

        let result =
            run_permissions(&root, &action("import-opencode", &["--dry-run"])).expect("import");
        assert_eq!(result["dry_run"], json!(true));
        let rules = result["policy"]["rules"].as_array().expect("rules");
        assert_eq!(rules.len(), 1);
        assert_eq!(rules[0]["action"], json!("deny"));
        assert_eq!(rules[0]["match"]["path"], json!("**/.env*"));

        let validated = run_permissions(&root, &action("validate", &[])).expect("validate");
        assert_eq!(validated["workspace_rules"], json!(0));

        let _ = std::fs::remove_dir_all(&project);
    }

    #[test]
    fn add_requires_action_and_matcher() {
        let project = temp_project("badadd");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let err = run_permissions(&root, &action("add", &["--tool", "read"]))
            .expect_err("missing action");
        assert!(err.to_string().contains("[usage]"));
        assert!(err.to_string().contains("allow|ask|deny"));

        let err2 = run_permissions(&root, &action("add", &["allow"])).expect_err("missing matcher");
        assert!(err2.to_string().contains("at least one matcher"));

        let _ = std::fs::remove_dir_all(&project);
    }

    #[test]
    fn approvals_list_revoke_roundtrip() {
        let project = temp_project("approvals");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        // Add a remembered (tui-command) allow rule, then list + revoke it.
        run_permissions(
            &root,
            &action(
                "add",
                &[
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
            ),
        )
        .expect("add");

        let listed = run_approvals(&root, &action("list", &[])).expect("list");
        assert_eq!(listed["command"], json!("list"));
        let entries = listed["entries"].as_array().expect("entries");
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0]["rule"]["id"], json!("allow-run-test"));
        assert_eq!(entries[0]["layer"], json!("user"));
        let summary = listed["summary"].as_array().expect("summary");
        assert!(summary
            .iter()
            .any(|l| l.as_str().unwrap_or("").contains("swift test")));

        let revoked = run_approvals(&root, &action("revoke", &["allow-run-test"])).expect("revoke");
        assert_eq!(revoked["removed"]["rule"]["id"], json!("allow-run-test"));
        assert_eq!(revoked["entries"], json!([]));

        let _ = std::fs::remove_dir_all(&project);
    }

    #[test]
    fn approvals_revoke_errors() {
        let project = temp_project("approvalserr");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let no_id = run_approvals(&root, &action("revoke", &[])).expect_err("no id");
        assert!(no_id.to_string().contains("requires a rule id"));

        let missing =
            run_approvals(&root, &action("revoke", &["missing-id"])).expect_err("missing");
        assert!(missing.to_string().contains("No remembered approval"));

        let _ = std::fs::remove_dir_all(&project);
    }

    #[test]
    fn approvals_help_for_unknown() {
        let project = temp_project("approvalshelp");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();

        let result = run_approvals(&root, &action("help", &[])).expect("help");
        assert_eq!(result["command"], json!("help"));
        assert!(result["usage"]
            .as_str()
            .unwrap()
            .contains("approvals revoke"));
        let workspace = policy::workspace_policy_path(&root)
            .to_string_lossy()
            .into_owned();
        let summary = result["summary"].as_array().expect("summary");
        assert!(summary
            .iter()
            .any(|l| l.as_str().unwrap_or("").contains(&workspace)));

        let _ = std::fs::remove_dir_all(&project);
    }

    #[test]
    fn iso_roundtrip_matches_format() {
        // 2026-05-14T12:00:00.000Z -> formatted "2026-05-14 12:00:00Z".
        let millis = parse_iso_millis("2026-05-14T12:00:00.789Z").expect("parse");
        assert_eq!(iso_from_millis(millis), "2026-05-14T12:00:00.789Z");
        assert_eq!(
            format_timestamp("2026-05-14T12:00:00.789+00:00"),
            "2026-05-14 12:00:00Z"
        );
        assert_eq!(
            format_timestamp("2026-13-14T12:00:00Z"),
            "2026-13-14T12:00:00Z"
        );
        assert_eq!(
            format_timestamp("2026-05-14T12:00:00.000Z"),
            "2026-05-14 12:00:00Z"
        );
    }
}
