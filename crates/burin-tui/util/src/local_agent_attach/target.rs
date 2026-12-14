//! Where an attach run is pointed: the server URL and the bearer credential.

use std::path::Path;

use anyhow::Result;
use serde::Deserialize;

use super::http::normalize_base_url;
use super::{usage_err, AttachOptions};

/// Where a run is pointed.
///
/// `Debug` deliberately omits the credential: this type is what a failing
/// assertion or a trace would print.
pub(super) struct AttachTarget {
    pub(super) base_url: String,
    pub(super) api_key: Option<String>,
}

impl std::fmt::Debug for AttachTarget {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("AttachTarget")
            .field("base_url", &self.base_url)
            .field("api_key", &self.api_key.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

/// Typed view of the `.burin/local-agent-server.json` discovery file. Only the
/// `base_url` is read; extra keys are tolerated (no `deny_unknown_fields`).
#[derive(Debug, Clone, Default, Deserialize)]
pub(super) struct DiscoveryFile {
    pub(super) base_url: Option<String>,
}

/// Decides where this run is pointed: an explicit URL, or the discovery file a
/// running `burin headless serve` wrote for this project.
pub(super) fn resolve_attach_target(
    options: &AttachOptions,
    project_root: &str,
) -> Result<AttachTarget> {
    Ok(AttachTarget {
        base_url: resolve_attach_base_url(options.base_url.as_deref(), project_root)?,
        api_key: options.api_key.clone(),
    })
}

pub(super) fn resolve_attach_base_url(
    base_url: Option<&str>,
    project_root: &str,
) -> Result<String> {
    if let Some(url) = base_url {
        let normalized = normalize_base_url(url);
        ensure_http_attach_base_url(&normalized)?;
        return Ok(normalized);
    }
    let raw = std::fs::read_to_string(discovery_file_path(project_root)).map_err(|_| {
        usage_err(
            "attach requires a server URL or an active .burin/local-agent-server.json from \
             `burin headless serve`",
        )
    })?;
    let discovery: DiscoveryFile = serde_json::from_str(&raw).map_err(|_| {
        usage_err(
            "attach requires a server URL or an active .burin/local-agent-server.json from \
             `burin headless serve`",
        )
    })?;
    let url = discovery.base_url.as_deref().ok_or_else(|| {
        usage_err(
            "attach requires a server URL or an active .burin/local-agent-server.json from \
             `burin headless serve`",
        )
    })?;
    let normalized = normalize_base_url(url);
    ensure_http_attach_base_url(&normalized)?;
    Ok(normalized)
}

fn ensure_http_attach_base_url(url: &str) -> Result<()> {
    if url.starts_with("ws://") || url.starts_with("wss://") {
        return Err(usage_err(
            "attach inspects Harn Agents API HTTP servers; use `burin --acp-url <url>` for ACP \
             WebSocket endpoints",
        ));
    }
    Ok(())
}

fn discovery_file_path(project_root: &str) -> std::path::PathBuf {
    Path::new(project_root)
        .join(".burin")
        .join("local-agent-server.json")
}
