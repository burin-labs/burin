//! Shared workspace-anchor slash command helper.
//!
//! The live Harn session owns anchor state. This module keeps the Rust TUI thin:
//! it validates command-line shape, resolves local paths, builds live ACP params,
//! and renders the returned anchor consistently.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

const MOUNT_MODES: &[&str] = &["read_only", "extend", "sandboxed"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WorkspaceAnchorCommand {
    Roots,
    AddRoot {
        path: PathBuf,
        mount_mode: String,
    },
    Reanchor {
        path: PathBuf,
        carry: bool,
        compact: bool,
    },
}

impl WorkspaceAnchorCommand {
    pub fn acp_params(&self, session_id: &str) -> Value {
        match self {
            Self::Roots => json!({ "sessionId": session_id }),
            Self::AddRoot { path, mount_mode } => json!({
                "sessionId": session_id,
                "path": path.to_string_lossy(),
                "mountMode": mount_mode,
                "reason": "tui Add Root",
            }),
            Self::Reanchor {
                path,
                carry,
                compact,
            } => json!({
                "sessionId": session_id,
                "path": path.to_string_lossy(),
                "carryTranscript": carry,
                "compact": compact,
                "reason": "tui Re-anchor",
            }),
        }
    }

    pub fn loading_notice(&self) -> String {
        match self {
            Self::Roots => "Loading workspace roots.".to_string(),
            Self::AddRoot { path, mount_mode } => {
                format!("Adding workspace root {} ({mount_mode}).", path.display())
            }
            Self::Reanchor { path, .. } => {
                format!("Re-anchoring workspace to {}.", path.display())
            }
        }
    }

    pub fn render_response(&self, value: &Value) -> String {
        match self {
            Self::Roots => render_anchor_result(value, "Workspace roots"),
            Self::AddRoot { path, mount_mode } => render_mutation_result(
                value,
                &format!("Added workspace root {} ({mount_mode})", path.display()),
            ),
            Self::Reanchor { path, .. } => render_mutation_result(
                value,
                &format!("Re-anchored workspace to {}", path.display()),
            ),
        }
    }
}

pub fn parse_workspace_anchor_command(
    project_root: &str,
    command: &str,
    args: &[String],
) -> Result<WorkspaceAnchorCommand> {
    match command {
        "/roots" => {
            parse_roots_args(args)?;
            Ok(WorkspaceAnchorCommand::Roots)
        }
        "/add-root" => {
            let request = parse_add_root_args(project_root, args)?;
            Ok(WorkspaceAnchorCommand::AddRoot {
                path: request.path,
                mount_mode: request.mount_mode,
            })
        }
        "/reanchor" => {
            let request = parse_reanchor_args(project_root, args)?;
            Ok(WorkspaceAnchorCommand::Reanchor {
                path: request.path,
                carry: request.carry,
                compact: request.compact,
            })
        }
        _ => Err(anyhow!("{command} is not a workspace-anchor command.")),
    }
}

pub fn parse_fork_to_new_session_command(
    project_root: &str,
    args: &[String],
) -> Result<WorkspaceAnchorCommand> {
    let request = parse_reanchor_like_args(
        project_root,
        args,
        "Usage: /fork-to-new-session <path> [--compact] [--no-carry]",
    )?;
    Ok(WorkspaceAnchorCommand::Reanchor {
        path: request.path,
        carry: request.carry,
        compact: request.compact,
    })
}

fn parse_roots_args(args: &[String]) -> Result<()> {
    match args {
        [] => Ok(()),
        [action] if matches!(action.as_str(), "list" | "status") => Ok(()),
        _ => Err(anyhow!("Usage: /roots")),
    }
}

#[derive(Debug)]
struct AddRootRequest {
    path: PathBuf,
    mount_mode: String,
}

fn parse_add_root_args(project_root: &str, args: &[String]) -> Result<AddRootRequest> {
    let mut path: Option<String> = None;
    let mut mount_mode: Option<String> = None;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--mode" {
            index += 1;
            let Some(value) = args.get(index) else {
                return Err(anyhow!(
                    "Usage: /add-root <path> [--mode read_only|extend|sandboxed]"
                ));
            };
            mount_mode = Some(normalize_mount_mode(value)?);
        } else if let Some(value) = arg.strip_prefix("--mode=") {
            mount_mode = Some(normalize_mount_mode(value)?);
        } else if arg.starts_with("--") {
            return Err(anyhow!(
                "Usage: /add-root <path> [--mode read_only|extend|sandboxed]"
            ));
        } else if path.is_none() {
            path = Some(arg.clone());
        } else if mount_mode.is_none() {
            mount_mode = Some(normalize_mount_mode(arg)?);
        } else {
            return Err(anyhow!(
                "Usage: /add-root <path> [--mode read_only|extend|sandboxed]"
            ));
        }
        index += 1;
    }

    let Some(path) = path else {
        return Err(anyhow!(
            "Usage: /add-root <path> [--mode read_only|extend|sandboxed]"
        ));
    };
    Ok(AddRootRequest {
        path: normalize_existing_directory(project_root, &path)?,
        mount_mode: mount_mode.unwrap_or_else(|| "read_only".to_string()),
    })
}

#[derive(Debug)]
struct ReanchorRequest {
    path: PathBuf,
    carry: bool,
    compact: bool,
}

fn parse_reanchor_args(project_root: &str, args: &[String]) -> Result<ReanchorRequest> {
    parse_reanchor_like_args(
        project_root,
        args,
        "Usage: /reanchor <path> [--compact] [--no-carry]",
    )
}

fn parse_reanchor_like_args(
    project_root: &str,
    args: &[String],
    usage: &'static str,
) -> Result<ReanchorRequest> {
    let mut path: Option<String> = None;
    let mut carry = true;
    let mut compact = false;
    for arg in args {
        match arg.as_str() {
            "--compact" => compact = true,
            "--no-compact" => compact = false,
            "--carry" | "--carry-conversation" => carry = true,
            "--no-carry" | "--new-conversation" => carry = false,
            value if value.starts_with("--") => {
                return Err(anyhow!(usage));
            }
            value if path.is_none() => path = Some(value.to_string()),
            _ => {
                return Err(anyhow!(usage));
            }
        }
    }

    let Some(path) = path else {
        return Err(anyhow!(usage));
    };
    Ok(ReanchorRequest {
        path: normalize_existing_directory(project_root, &path)?,
        carry,
        compact,
    })
}

fn normalize_mount_mode(raw: &str) -> Result<String> {
    let normalized = raw.trim().to_ascii_lowercase().replace('-', "_");
    if MOUNT_MODES.contains(&normalized.as_str()) {
        Ok(normalized)
    } else {
        Err(anyhow!(
            "Unknown mount mode '{raw}'. Expected read_only, extend, or sandboxed."
        ))
    }
}

fn normalize_existing_directory(project_root: &str, raw: &str) -> Result<PathBuf> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("Workspace path cannot be empty."));
    }
    let path = Path::new(trimmed);
    let candidate = if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    };
    let canonical = candidate
        .canonicalize()
        .map_err(|_| anyhow!("Workspace path does not exist: {}", candidate.display()))?;
    if !canonical.is_dir() {
        return Err(anyhow!(
            "Workspace path is not a directory: {}",
            canonical.display()
        ));
    }
    Ok(canonical)
}

fn render_mutation_result(value: &Value, prefix: &str) -> String {
    if let Some(error) = error_message(value) {
        return error;
    }
    if let Some(anchor) = value
        .get("workspace_anchor")
        .or_else(|| value.get("workspaceAnchor"))
    {
        return format!("{prefix}.\n{}", render_anchor(anchor));
    }
    if let Some(text) = value.as_str().filter(|text| !text.trim().is_empty()) {
        return text.to_string();
    }
    format!("{prefix}.")
}

fn render_anchor_result(value: &Value, title: &str) -> String {
    if let Some(error) = error_message(value) {
        return error;
    }
    if let Some(anchor) = value
        .get("workspace_anchor")
        .or_else(|| value.get("workspaceAnchor"))
    {
        return format!("{title}\n{}", render_anchor(anchor));
    }
    if let Some(text) = value.as_str().filter(|text| !text.trim().is_empty()) {
        return text.to_string();
    }
    value.to_string()
}

fn error_message(value: &Value) -> Option<String> {
    if value.get("ok").and_then(Value::as_bool) == Some(false) {
        return value
            .get("error")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| Some(value.to_string()));
    }
    value
        .get("error")
        .and_then(Value::as_str)
        .filter(|error| !error.trim().is_empty())
        .map(str::to_string)
}

fn render_anchor(anchor: &Value) -> String {
    let primary = anchor
        .get("primary")
        .and_then(Value::as_str)
        .unwrap_or("<unknown>");
    let mut lines = vec![format!("primary: {primary}")];
    let additional = anchor
        .get("additional_roots")
        .or_else(|| anchor.get("additionalRoots"))
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    if additional.is_empty() {
        lines.push("additional roots: none".to_string());
    } else {
        lines.push("additional roots:".to_string());
        for root in additional {
            let path = root
                .get("path")
                .and_then(Value::as_str)
                .unwrap_or("<unknown>");
            let mode = root
                .get("mount_mode")
                .or_else(|| root.get("mountMode"))
                .and_then(Value::as_str)
                .unwrap_or("extend");
            lines.push(format!("- {mode}: {path}"));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_add_root_path_and_mount_mode() {
        let dir = tempfile::tempdir().unwrap();
        let extra = dir.path().join("extra");
        std::fs::create_dir(&extra).unwrap();
        let args = vec![
            "extra".to_string(),
            "--mode".to_string(),
            "sandboxed".to_string(),
        ];
        let parsed = parse_add_root_args(dir.path().to_str().unwrap(), &args).unwrap();
        assert_eq!(parsed.path, extra.canonicalize().unwrap());
        assert_eq!(parsed.mount_mode, "sandboxed");
    }

    #[test]
    fn add_root_defaults_to_read_only() {
        let dir = tempfile::tempdir().unwrap();
        let args = vec![".".to_string()];
        let parsed = parse_add_root_args(dir.path().to_str().unwrap(), &args).unwrap();
        assert_eq!(parsed.path, dir.path().canonicalize().unwrap());
        assert_eq!(parsed.mount_mode, "read_only");
    }

    #[test]
    fn roots_rejects_extra_args() {
        let args = vec!["list".to_string(), "extra".to_string()];
        parse_roots_args(&args).unwrap_err();
    }

    #[test]
    fn parses_reanchor_flags() {
        let dir = tempfile::tempdir().unwrap();
        let args = vec![
            ".".to_string(),
            "--compact".to_string(),
            "--no-carry".to_string(),
        ];
        let parsed = parse_reanchor_args(dir.path().to_str().unwrap(), &args).unwrap();
        assert_eq!(parsed.path, dir.path().canonicalize().unwrap());
        assert!(parsed.compact);
        assert!(!parsed.carry);
    }

    #[test]
    fn parses_fork_to_new_session_as_reanchor_target() {
        let dir = tempfile::tempdir().unwrap();
        let args = vec![".".to_string(), "--no-carry".to_string()];
        let parsed = parse_fork_to_new_session_command(dir.path().to_str().unwrap(), &args)
            .expect("fork target");
        match parsed {
            WorkspaceAnchorCommand::Reanchor {
                path,
                carry,
                compact,
            } => {
                assert_eq!(path, dir.path().canonicalize().unwrap());
                assert!(!carry);
                assert!(!compact);
            }
            other => panic!("expected reanchor target, got {other:?}"),
        }
    }

    #[test]
    fn rejects_unknown_mount_mode() {
        let dir = tempfile::tempdir().unwrap();
        let args = vec![".".to_string(), "--mode".to_string(), "write".to_string()];
        let error = parse_add_root_args(dir.path().to_str().unwrap(), &args).unwrap_err();
        assert!(error.to_string().contains("Unknown mount mode"));
    }

    #[test]
    fn renders_workspace_anchor() {
        let text = render_anchor(&json!({
            "primary": "/repo",
            "additional_roots": [
                {"path": "/docs", "mount_mode": "read_only"}
            ]
        }));
        assert!(text.contains("primary: /repo"));
        assert!(text.contains("- read_only: /docs"));
    }
}
