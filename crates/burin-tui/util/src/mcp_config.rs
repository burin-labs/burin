//! Harn owns discovery, transport, OAuth, and catalog merging. The TUI reads
//! `mcp.json`, decodes Harn's effective catalog, and updates explicit decisions.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::paths;

mod filesystem_arguments;
mod runtime_projection;
pub use runtime_projection::{configured_http_authorization, runtime_server_configs};

pub const MCP_ALLOWLIST_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum McpItemKind {
    Tool,
    Resource,
    Prompt,
}

impl McpItemKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Tool => "tool",
            Self::Resource => "resource",
            Self::Prompt => "prompt",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "tool" | "tools" => Some(Self::Tool),
            "resource" | "resources" => Some(Self::Resource),
            "prompt" | "prompts" => Some(Self::Prompt),
            _ => None,
        }
    }
}

impl fmt::Display for McpItemKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAllowlistItem {
    pub server: String,
    pub kind: McpItemKind,
    pub name: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAllowlist {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default = "default_true")]
    pub default_enabled: bool,
    #[serde(default)]
    pub items: Vec<McpAllowlistItem>,
}

impl Default for McpAllowlist {
    fn default() -> Self {
        Self {
            schema_version: MCP_ALLOWLIST_SCHEMA_VERSION,
            default_enabled: true,
            items: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpCatalog {
    pub schema_version: u32,
    pub default_enabled: bool,
    pub servers: Vec<McpCatalogServer>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpCatalogServer {
    pub name: String,
    pub items: Vec<McpCatalogItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpCatalogItem {
    pub kind: McpItemKind,
    pub name: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpItemDecision {
    pub server: String,
    pub kind: McpItemKind,
    pub name: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpConfiguredServer {
    pub name: String,
    pub transport: String,
    pub url: Option<String>,
    /// True when the server carries a `byo` OAuth block (client id/secret) in
    /// `mcp.json`. Lets `/mcp list` flag servers that may need `/mcp auth`.
    pub has_auth: bool,
    /// Where this server was declared: `user` (`~/.burin/mcp.json`) or
    /// `project` (`<root>/.burin/mcp.json`). A project entry overrides a user
    /// entry of the same name.
    pub scope: McpServerScope,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum McpServerScope {
    User,
    Project,
}

impl McpServerScope {
    pub fn as_str(self) -> &'static str {
        match self {
            McpServerScope::User => "user",
            McpServerScope::Project => "project",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpHttpServerConfig {
    pub name: String,
    pub url: String,
    pub client_id: Option<String>,
    pub client_secret_id: Option<String>,
    pub scopes: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpHttpAuthorizationConfig {
    pub name: String,
    pub url: String,
    pub client_id: Option<String>,
    pub client_secret_id: Option<String>,
    pub scopes: Option<String>,
}

/// A local stdio MCP server the user (or the agent, once approved) wants Harn to
/// launch: `command` plus `args` run as a child process that speaks MCP over
/// stdio. `env` supplies process environment (e.g. an API token placeholder).
/// Harn owns the actual spawn + lifecycle; this only describes the `mcp.json`
/// entry.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct McpStdioServerConfig {
    pub name: String,
    pub command: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
}

impl McpStdioServerConfig {
    /// The exact command line Harn will execute, joined for display. Callers
    /// echo this verbatim (untruncated) before writing, so the user can vet the
    /// code that will run on their machine — the MCP 2025-11-25 stdio-consent
    /// requirement.
    pub fn display_command(&self) -> String {
        std::iter::once(self.command.as_str())
            .chain(self.args.iter().map(String::as_str))
            .collect::<Vec<_>>()
            .join(" ")
    }
}

fn default_schema_version() -> u32 {
    MCP_ALLOWLIST_SCHEMA_VERSION
}

fn default_true() -> bool {
    true
}

pub fn user_mcp_config_path() -> Result<PathBuf, String> {
    paths::config_dir()
        .map(|dir| dir.join("mcp.json"))
        .ok_or_else(|| "Could not resolve ~/.burin for mcp.json.".to_string())
}

pub fn project_mcp_config_path(project_root: &str) -> PathBuf {
    Path::new(project_root).join(".burin").join("mcp.json")
}

/// The project layer every READER consults, or `None` for a data-only
/// workspace or a folder that is not trusted. Each server listed there is a
/// command Harn starts when a turn begins.
pub(crate) fn readable_project_mcp_config_path(project_root: &str) -> Option<PathBuf> {
    (crate::workspace_authority::project_config_readable()
        && crate::workspace_trust::allows_project_programs(project_root.as_ref()))
    .then(|| project_mcp_config_path(project_root))
}

pub fn load_catalog_request(project_root: &str) -> Result<Value, String> {
    let user = match user_mcp_config_path() {
        Ok(path) => load_json_if_exists(&path)?,
        Err(_) => None,
    };
    let overlay = match readable_project_mcp_config_path(project_root) {
        Some(path) => load_json_if_exists(&path)?,
        None => None,
    };
    let advertised = advertised_from_docs([user.as_ref(), overlay.as_ref()].into_iter().flatten());

    let mut params = Map::new();
    if let Some(value) = user {
        params.insert("allowlist".to_string(), value);
    }
    if let Some(value) = overlay {
        params.insert("overlay".to_string(), value);
    }
    params.insert("advertised".to_string(), advertised);
    Ok(Value::Object(params))
}

pub fn parse_catalog(value: &Value) -> Result<McpCatalog, String> {
    serde_json::from_value(value.clone()).map_err(|error| format!("invalid MCP catalog: {error}"))
}

pub fn configured_servers(project_root: &str) -> Result<Vec<McpConfiguredServer>, String> {
    let mut merged = BTreeMap::new();
    let mut layers = Vec::with_capacity(2);
    if let Ok(user_path) = user_mcp_config_path() {
        layers.push((user_path, McpServerScope::User));
    }
    if let Some(project_path) = readable_project_mcp_config_path(project_root) {
        layers.push((project_path, McpServerScope::Project));
    }
    for (path, scope) in layers {
        let Some(doc) = load_json_if_exists(&path)? else {
            continue;
        };
        for server in configured_servers_from_doc(&doc, scope) {
            merged.insert(server.name.clone(), server);
        }
    }
    Ok(merged.into_values().collect())
}

/// Remove a server from `~/.burin/mcp.json`. Project-overlay (`<root>/.burin`)
/// and first-party (`harn.toml`) servers are never written here, so they cannot
/// be removed via this path — the caller surfaces that to the user. Returns
/// `(path, removed)`: `removed` is `true` if a `mcpServers` entry was actually
/// dropped, `false` if the user config had no such entry (idempotent no-op).
pub fn remove_user_server(name: &str) -> Result<(PathBuf, bool), String> {
    let path = user_mcp_config_path()?;
    let removed = remove_user_server_at(&path, name)?;
    Ok((path, removed))
}

pub fn remove_user_server_at(path: &Path, name: &str) -> Result<bool, String> {
    let Some(mut doc) = load_json_if_exists(path)? else {
        return Ok(false);
    };
    let Some(object) = doc.as_object_mut() else {
        return Err(format!("{} must contain a JSON object", path.display()));
    };
    let Some(servers) = object.get_mut("mcpServers").and_then(Value::as_object_mut) else {
        return Ok(false);
    };
    if servers.remove(name).is_none() {
        return Ok(false);
    }
    // Drop allowlist decisions scoped to the removed server so the config does
    // not accrete orphan `items` rows.
    if let Some(items) = object.get_mut("items").and_then(Value::as_array_mut) {
        items.retain(|item| item.get("server").and_then(Value::as_str) != Some(name));
    }
    write_json_atomic(path, &doc)?;
    Ok(true)
}

/// Render the `mcp.json`-configured servers as a compact, CLI-readable table.
/// This is the inline `/mcp list` surface — it works in headless/eval mode
/// where the interactive picker overlay does not render. It reports each
/// server's transport, endpoint, scope (user/project), and whether it carries
/// OAuth config. First-party servers declared in `harn.toml` (e.g.
/// `burin-harness-debugger`) load lazily and surface through the live catalog
/// (`/mcp status`), not `mcp.json`, so they are noted but not enumerated here.
pub fn render_server_list(servers: &[McpConfiguredServer], user_path: &Path) -> String {
    if servers.is_empty() {
        return localized_format!("No MCP servers configured in mcp.json.\nConnect a well-known server with `/mcp add <name>` (see `/mcp presets`),\nadd a local one with `/mcp add-stdio <name> <command> [args...]`, or a\nremote one with `/mcp add-http <name> <url>` (writes {}). Run `/mcp status`\nto see first-party and lazily-loaded servers from the live catalog.",
            user_path.display());
    }
    let name_width = servers
        .iter()
        .map(|server| server.name.len())
        .max()
        .unwrap_or(4)
        .max(4);
    let mut lines = vec![localized_format!(
        "Configured MCP servers ({}):",
        servers.len()
    )];
    for server in servers {
        let endpoint = server.url.as_deref().unwrap_or("(stdio command)");
        let mut tags = vec![server.scope.as_str().to_string()];
        if server.has_auth {
            tags.push("oauth".to_string());
        }
        lines.push(format!(
            "  {:<width$}  {:<6}  {}  [{}]",
            server.name,
            server.transport,
            endpoint,
            tags.join(", "),
            width = name_width
        ));
    }
    lines.push(String::new());
    lines.push(
        crate::localization::translate(
            "Run `/mcp status` to fetch live tool/resource health from Harn, \
         `/mcp auth <server>` to authenticate, or `/mcp remove <server>` to delete.",
        )
        .to_string(),
    );
    lines.join("\n")
}

pub fn configured_server_url(project_root: &str, name: &str) -> Result<Option<String>, String> {
    Ok(configured_servers(project_root)?
        .into_iter()
        .find(|server| server.name == name)
        .and_then(|server| server.url))
}

pub fn set_user_item_enabled(decision: &McpItemDecision) -> Result<PathBuf, String> {
    let path = user_mcp_config_path()?;
    set_item_enabled_at(&path, decision)?;
    Ok(path)
}

pub fn upsert_user_http_server(config: &McpHttpServerConfig) -> Result<PathBuf, String> {
    let path = user_mcp_config_path()?;
    upsert_http_server_at(&path, config)?;
    Ok(path)
}

pub fn upsert_http_server_at(path: &Path, config: &McpHttpServerConfig) -> Result<(), String> {
    validate_http_server_config(config)?;
    let name = non_blank(&config.name)
        .expect("validate_http_server_config requires a non-blank name")
        .to_string();
    let url = non_blank(&config.url)
        .expect("validate_http_server_config requires a non-blank URL")
        .to_string();
    let mut doc = match load_json_if_exists(path)? {
        Some(Value::Object(map)) => Value::Object(map),
        Some(_) => return Err(format!("{} must contain a JSON object", path.display())),
        None => Value::Object(Map::new()),
    };
    let object = doc
        .as_object_mut()
        .expect("doc is created or loaded as an object");
    let servers = object
        .entry("mcpServers")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| format!("{} field 'mcpServers' must be an object", path.display()))?;
    let mut server = servers
        .get(&name)
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    server.insert("transport".to_string(), json!("http"));
    server.insert("url".to_string(), json!(url));
    for legacy in [
        "command",
        "args",
        "env",
        "clientId",
        "clientSecret",
        "scopes",
        "client_id",
        "client_secret",
    ] {
        server.remove(legacy);
    }

    let mut auth = Map::new();
    if let Some(client_id) = config.client_id.as_deref().and_then(non_blank) {
        auth.insert("mode".to_string(), json!("byo"));
        auth.insert("client_id".to_string(), json!(client_id));
    }
    if let Some(client_secret_id) = config.client_secret_id.as_deref().and_then(non_blank) {
        auth.insert("mode".to_string(), json!("byo"));
        auth.insert("client_secret_id".to_string(), json!(client_secret_id));
    }
    if let Some(scopes) = config.scopes.as_deref().and_then(non_blank) {
        auth.insert("scopes".to_string(), json!(scopes));
    }
    if auth.is_empty() {
        server.remove("auth");
    } else {
        server.insert("auth".to_string(), Value::Object(auth));
    }
    servers.insert(name, Value::Object(server));
    write_json_atomic(path, &doc)
}

/// Write (or replace) a local stdio MCP server in `~/.burin/mcp.json`. Mirrors
/// [`upsert_user_http_server`] for the stdio transport: it strips any HTTP-only
/// keys so a server converted from HTTP does not carry a stale `url`/`auth`, and
/// writes a canonical `{command, args, env?}` entry that Harn boots lazily.
pub fn upsert_user_stdio_server(config: &McpStdioServerConfig) -> Result<PathBuf, String> {
    let path = user_mcp_config_path()?;
    upsert_stdio_server_at(&path, config)?;
    Ok(path)
}

/// Write a repository-owned stdio MCP server to `<project>/.burin/mcp.json`.
/// This is the promotion seam for reviewed local tool packages: every Burin
/// projection reads the same checked-in declaration, while Harn owns server
/// launch, discovery, and tool dispatch.
pub fn upsert_project_stdio_server(
    project_root: &str,
    config: &McpStdioServerConfig,
) -> Result<PathBuf, String> {
    let path = project_mcp_config_path(project_root);
    upsert_stdio_server_at(&path, config)?;
    Ok(path)
}

pub fn upsert_stdio_server_at(path: &Path, config: &McpStdioServerConfig) -> Result<(), String> {
    validate_stdio_server_config(config)?;
    let name = non_blank(&config.name)
        .expect("validate_stdio_server_config requires a non-blank name")
        .to_string();
    let command = non_blank(&config.command)
        .expect("validate_stdio_server_config requires a non-blank command")
        .to_string();
    let mut doc = match load_json_if_exists(path)? {
        Some(Value::Object(map)) => Value::Object(map),
        Some(_) => return Err(format!("{} must contain a JSON object", path.display())),
        None => Value::Object(Map::new()),
    };
    let object = doc
        .as_object_mut()
        .expect("doc is created or loaded as an object");
    let servers = object
        .entry("mcpServers")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| format!("{} field 'mcpServers' must be an object", path.display()))?;
    let mut server = servers
        .get(&name)
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    server.insert("command".to_string(), json!(command));
    server.insert(
        "args".to_string(),
        Value::Array(config.args.iter().map(|arg| json!(arg)).collect()),
    );
    // Drop HTTP-only keys so an entry re-pointed from HTTP to stdio is clean.
    for http_only in [
        "transport",
        "url",
        "auth",
        "clientId",
        "clientSecret",
        "scopes",
    ] {
        server.remove(http_only);
    }
    if config.env.is_empty() {
        server.remove("env");
    } else {
        let mut env = Map::new();
        for (key, value) in &config.env {
            env.insert(key.clone(), json!(value));
        }
        server.insert("env".to_string(), Value::Object(env));
    }
    servers.insert(name, Value::Object(server));
    write_json_atomic(path, &doc)
}

/// True when `name` resolves to a server in the effective (user + project)
/// `mcp.json`. Lets a client avoid re-prompting to connect a server the user
/// already configured.
pub fn server_is_configured(project_root: &str, name: &str) -> Result<bool, String> {
    Ok(configured_servers(project_root)?
        .iter()
        .any(|server| server.name == name))
}

pub fn set_item_enabled_at(path: &Path, decision: &McpItemDecision) -> Result<(), String> {
    let mut doc = match load_json_if_exists(path)? {
        Some(Value::Object(map)) => Value::Object(map),
        Some(_) => return Err(format!("{} must contain a JSON object", path.display())),
        None => Value::Object(Map::new()),
    };
    let object = doc
        .as_object_mut()
        .expect("doc is created or loaded as an object");
    object
        .entry("schemaVersion")
        .or_insert_with(|| json!(MCP_ALLOWLIST_SCHEMA_VERSION));
    object
        .entry("defaultEnabled")
        .or_insert_with(|| json!(true));
    let default_enabled = object
        .get("defaultEnabled")
        .and_then(Value::as_bool)
        .unwrap_or(true);

    let mut next_items = Vec::new();
    if let Some(existing) = object.get("items") {
        let items = existing
            .as_array()
            .ok_or_else(|| format!("{} field 'items' must be an array", path.display()))?;
        for item in items {
            if !same_decision_item(item, decision)? {
                validate_item(item, path)?;
                next_items.push(item.clone());
            }
        }
    }

    if decision.enabled != default_enabled {
        next_items.push(json!({
            "server": decision.server,
            "kind": decision.kind.as_str(),
            "name": decision.name,
            "enabled": decision.enabled,
        }));
    }
    next_items.sort_by_key(item_sort_key);
    object.insert("items".to_string(), Value::Array(next_items));
    write_json_atomic(path, &doc)
}

fn configured_servers_from_doc(doc: &Value, scope: McpServerScope) -> Vec<McpConfiguredServer> {
    let Some(server_map) = doc.get("mcpServers").and_then(Value::as_object) else {
        return Vec::new();
    };
    server_map
        .iter()
        .filter_map(|(name, raw)| {
            let raw = raw.as_object()?;
            let transport = raw
                .get("transport")
                .and_then(Value::as_str)
                .unwrap_or("stdio")
                .to_string();
            let url = raw
                .get("url")
                .and_then(Value::as_str)
                .filter(|value| !value.trim().is_empty())
                .map(str::to_string);
            let auth = raw.get("auth").and_then(Value::as_object);
            let has_auth = auth
                .map(|auth| {
                    string_field_any(auth, &["client_id", "clientId", "client-id"]).is_some()
                        || string_field_any(
                            auth,
                            &["client_secret_id", "clientSecretID", "client-secret-id"],
                        )
                        .is_some()
                })
                .unwrap_or(false);
            Some(McpConfiguredServer {
                name: name.clone(),
                transport,
                url,
                has_auth,
                scope,
            })
        })
        .collect()
}

fn string_field_any(object: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| {
        object
            .get(*key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(ToString::to_string)
    })
}

fn validate_http_server_config(config: &McpHttpServerConfig) -> Result<(), String> {
    if non_blank(&config.name).is_none() {
        return Err("MCP server name is required.".to_string());
    }
    let url = non_blank(&config.url).ok_or_else(|| "MCP server URL is required.".to_string())?;
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("MCP HTTP server URL must start with http:// or https://.".to_string());
    }
    if config
        .client_secret_id
        .as_deref()
        .and_then(non_blank)
        .is_some()
        && config.client_id.as_deref().and_then(non_blank).is_none()
    {
        return Err(
            "OAuth client ID is required when an MCP client secret is configured.".to_string(),
        );
    }
    Ok(())
}

fn validate_stdio_server_config(config: &McpStdioServerConfig) -> Result<(), String> {
    if non_blank(&config.name).is_none() {
        return Err("MCP server name is required.".to_string());
    }
    if non_blank(&config.command).is_none() {
        return Err("A launch command is required for a stdio MCP server.".to_string());
    }
    Ok(())
}

fn non_blank(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

fn advertised_from_docs<'a>(docs: impl Iterator<Item = &'a Value>) -> Value {
    let mut items = BTreeSet::new();
    for doc in docs {
        let Some(array) = doc.get("items").and_then(Value::as_array) else {
            continue;
        };
        for item in array {
            let Some(server) = item.get("server").and_then(Value::as_str) else {
                continue;
            };
            let Some(kind) = item
                .get("kind")
                .and_then(Value::as_str)
                .and_then(McpItemKind::parse)
            else {
                continue;
            };
            let Some(name) = item.get("name").and_then(Value::as_str) else {
                continue;
            };
            items.insert((server.to_string(), kind, name.to_string()));
        }
    }

    let mut advertised: BTreeMap<String, Vec<Value>> = BTreeMap::new();
    for (server, kind, name) in items {
        advertised
            .entry(server)
            .or_default()
            .push(json!({ "kind": kind.as_str(), "name": name }));
    }
    serde_json::to_value(advertised).unwrap_or_else(|_| json!({}))
}

fn load_json_if_exists(path: &Path) -> Result<Option<Value>, String> {
    if !path.exists() {
        return Ok(None);
    }
    let text = burin_tui_durable_file::read_to_string(path)
        .map_err(|error| format!("failed to read {}: {error}", path.display()))?;
    let value = serde_json::from_str(&text)
        .map_err(|error| format!("failed to parse {}: {error}", path.display()))?;
    Ok(Some(value))
}

fn same_decision_item(item: &Value, decision: &McpItemDecision) -> Result<bool, String> {
    let Some(object) = item.as_object() else {
        return Ok(false);
    };
    let kind = object
        .get("kind")
        .and_then(Value::as_str)
        .and_then(McpItemKind::parse);
    Ok(
        object.get("server").and_then(Value::as_str) == Some(decision.server.as_str())
            && kind == Some(decision.kind)
            && object.get("name").and_then(Value::as_str) == Some(decision.name.as_str()),
    )
}

fn validate_item(item: &Value, path: &Path) -> Result<(), String> {
    let Some(object) = item.as_object() else {
        return Err(format!(
            "{} field 'items' contains a non-object",
            path.display()
        ));
    };
    let valid = object.get("server").and_then(Value::as_str).is_some()
        && object
            .get("kind")
            .and_then(Value::as_str)
            .and_then(McpItemKind::parse)
            .is_some()
        && object.get("name").and_then(Value::as_str).is_some()
        && object.get("enabled").and_then(Value::as_bool).is_some();
    if valid {
        Ok(())
    } else {
        Err(format!(
            "{} field 'items' contains an invalid MCP allowlist entry",
            path.display()
        ))
    }
}

fn item_sort_key(item: &Value) -> (String, String, String) {
    (
        item.get("server")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        item.get("kind")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        item.get("name")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
    )
}

fn write_json_atomic(path: &Path, value: &Value) -> Result<(), String> {
    burin_tui_durable_file::replace_json(path, value).map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;

    #[test]
    fn catalog_request_passes_allowlists_and_known_items_to_harn() {
        let dir = tempfile::TempDir::new().unwrap();
        let _env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
        let config_dir = dir.path().join("home-burin");
        std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
        std::fs::create_dir_all(&config_dir).unwrap();
        std::fs::write(
            config_dir.join("mcp.json"),
            r#"{
              "schemaVersion": 1,
              "defaultEnabled": true,
              "items": [
                { "server": "github", "kind": "tool", "name": "create_issue", "enabled": false }
              ]
            }"#,
        )
        .unwrap();
        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(project_dir.join(".burin")).unwrap();
        crate::workspace_trust::declare_trusted_for_run(&project_dir.to_string_lossy());
        std::fs::write(
            project_dir.join(".burin").join("mcp.json"),
            r#"{
              "items": [
                { "server": "linear", "kind": "prompt", "name": "summarize", "enabled": true }
              ]
            }"#,
        )
        .unwrap();

        let request = load_catalog_request(project_dir.to_str().unwrap()).unwrap();
        assert_eq!(request["allowlist"]["defaultEnabled"], json!(true));
        assert_eq!(request["overlay"]["items"][0]["server"], json!("linear"));
        assert_eq!(
            request["advertised"]["github"][0]["name"],
            json!("create_issue")
        );
        assert_eq!(request["advertised"]["linear"][0]["kind"], json!("prompt"));
    }

    #[test]
    fn set_item_enabled_preserves_server_config_and_prunes_default_decisions() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");
        std::fs::write(
            &path,
            r#"{
              "mcpServers": {
                "remote": { "transport": "streamable-http", "url": "https://example.com/mcp" }
              },
              "defaultEnabled": true,
              "items": [
                { "server": "github", "kind": "tool", "name": "create_issue", "enabled": false }
              ]
            }"#,
        )
        .unwrap();
        set_item_enabled_at(
            &path,
            &McpItemDecision {
                server: "github".to_string(),
                kind: McpItemKind::Tool,
                name: "create_issue".to_string(),
                enabled: true,
            },
        )
        .unwrap();

        let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(
            saved["mcpServers"]["remote"]["url"],
            json!("https://example.com/mcp")
        );
        assert_eq!(saved["schemaVersion"], json!(1));
        assert_eq!(saved["items"], json!([]));
    }

    #[test]
    fn configured_server_url_uses_project_overlay() {
        let dir = tempfile::TempDir::new().unwrap();
        let _env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
        let config_dir = dir.path().join("home-burin");
        std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
        std::fs::create_dir_all(&config_dir).unwrap();
        std::fs::write(
            config_dir.join("mcp.json"),
            r#"{"mcpServers":{"docs":{"transport":"streamable-http","url":"https://global.example/mcp"}}}"#,
        )
        .unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).unwrap();
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        std::fs::write(
            project.join(".burin").join("mcp.json"),
            r#"{"mcpServers":{"docs":{"transport":"http","url":"https://project.example/mcp"}}}"#,
        )
        .unwrap();

        assert_eq!(
            configured_server_url(project.to_str().unwrap(), "docs").unwrap(),
            Some("https://project.example/mcp".to_string())
        );
    }

    #[test]
    fn configured_http_authorization_uses_project_overlay_auth_reference() {
        let dir = tempfile::TempDir::new().unwrap();
        let _env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
        let config_dir = dir.path().join("home-burin");
        std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
        std::fs::create_dir_all(&config_dir).unwrap();
        std::fs::write(
            config_dir.join("mcp.json"),
            r#"{"mcpServers":{"docs":{"transport":"streamable-http","url":"https://global.example/mcp","auth":{"client_id":"global-client","client_secret_id":"mcp/global-secret","scopes":"global"}}}}"#,
        )
        .unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).unwrap();
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        std::fs::write(
            project.join(".burin").join("mcp.json"),
            r#"{"mcpServers":{"docs":{"transport":"http","url":"https://project.example/mcp","auth":{"client_id":"project-client","client_secret_id":"mcp/project-secret","scopes":"read:docs"}}}}"#,
        )
        .unwrap();

        let auth = configured_http_authorization(project.to_str().unwrap(), "docs")
            .unwrap()
            .expect("configured auth");
        assert_eq!(auth.name, "docs");
        assert_eq!(auth.url, "https://project.example/mcp");
        assert_eq!(auth.client_id.as_deref(), Some("project-client"));
        assert_eq!(auth.client_secret_id.as_deref(), Some("mcp/project-secret"));
        assert_eq!(auth.scopes.as_deref(), Some("read:docs"));
    }

    #[test]
    fn runtime_server_configs_return_harn_ready_specs() {
        let dir = tempfile::TempDir::new().unwrap();
        let _env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
        let config_dir = dir.path().join("home-burin");
        std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
        std::fs::create_dir_all(&config_dir).unwrap();
        std::fs::write(
            config_dir.join("mcp.json"),
            r#"{
              "mcpServers": {
                "docs": {
                  "transport": "streamable-http",
                  "url": "https://global.example/mcp"
                },
                "fs": {
                  "command": "npx",
                  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/missing-root"],
                  "env": { "TOKEN_ENV": "abc" },
                  "protocolMode": "rc",
                  "protocolVersion": "2025-03-26"
                }
              }
            }"#,
        )
        .unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).unwrap();
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        std::fs::write(
            project.join(".burin").join("mcp.json"),
            r#"{
              "mcpServers": {
                "docs": {
                  "transport": "http",
                  "url": "https://project.example/mcp",
                  "eagerSchemas": true,
                  "protocol_mode": "stable"
                }
              }
            }"#,
        )
        .unwrap();

        let specs = runtime_server_configs(project.to_str().unwrap()).unwrap();
        assert_eq!(specs.len(), 2);
        let docs = specs
            .iter()
            .find(|spec| spec["name"] == json!("docs"))
            .expect("docs spec");
        assert_eq!(docs["lazy"], json!(true));
        assert_eq!(docs["transport"], json!("http"));
        assert_eq!(docs["url"], json!("https://project.example/mcp"));
        assert_eq!(docs["eager_schemas"], json!(true));
        // User configs may still carry protocolMode/protocol_mode; the Harn
        // runtime spec must not emit the removed client option.
        assert!(docs.get("protocol_mode").is_none());
        assert!(docs.get("protocolMode").is_none());
        assert!(docs.get("command").is_none());

        let fs = specs
            .iter()
            .find(|spec| spec["name"] == json!("fs"))
            .expect("filesystem spec");
        assert_eq!(fs["transport"], json!("stdio"));
        assert_eq!(fs["command"], json!("npx"));
        assert_eq!(
            fs["args"],
            json!([
                "-y",
                "@modelcontextprotocol/server-filesystem",
                project.to_str().unwrap()
            ])
        );
        assert_eq!(fs["env"]["TOKEN_ENV"], json!("abc"));
        assert_eq!(fs["cwd"], json!(project.to_str().unwrap()));
        assert!(fs.get("protocol_mode").is_none());
        assert!(fs.get("protocolMode").is_none());
        assert_eq!(fs["protocol_version"], json!("2025-03-26"));
    }

    #[test]
    fn runtime_server_configs_keep_project_servers_without_a_user_home() {
        let dir = tempfile::TempDir::new().unwrap();
        let _env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
        let project = dir.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).unwrap();
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        std::fs::write(
            project.join(".burin").join("mcp.json"),
            r#"{
              "mcpServers": {
                "project-worker": {
                  "command": "/opt/burin/harn",
                  "args": ["serve", "mcp", "worker.harn"]
                }
              }
            }"#,
        )
        .unwrap();

        let specs = runtime_server_configs(project.to_str().unwrap()).unwrap();

        assert_eq!(specs.len(), 1, "project layer stays usable without HOME");
        assert_eq!(specs[0]["name"], json!("project-worker"));
        assert_eq!(specs[0]["transport"], json!("stdio"));
        assert_eq!(specs[0]["command"], json!("/opt/burin/harn"));
        assert_eq!(specs[0]["cwd"], json!(project.to_str().unwrap()));
    }

    #[test]
    fn runtime_server_configs_recognize_versioned_filesystem_package_ref() {
        let dir = tempfile::TempDir::new().unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(&project).unwrap();
        let args = filesystem_arguments::normalized_filesystem_arguments(
            vec![
                "-y".to_string(),
                "@modelcontextprotocol/server-filesystem@latest".to_string(),
            ],
            project.to_str().unwrap(),
        );

        assert_eq!(
            args,
            vec![
                "-y".to_string(),
                "@modelcontextprotocol/server-filesystem@latest".to_string(),
                project.to_str().unwrap().to_string(),
            ]
        );
    }

    #[test]
    fn upsert_http_server_writes_auth_reference_without_plaintext_secret() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");
        std::fs::write(
            &path,
            r#"{
              "mcpServers": {
                "docs": {
                  "transport": "stdio",
                  "command": "node",
                  "clientSecret": "old-secret",
                  "protocolMode": "rc"
                }
              },
              "items": [
                { "server": "github", "kind": "tool", "name": "create_issue", "enabled": false }
              ]
            }"#,
        )
        .unwrap();

        upsert_http_server_at(
            &path,
            &McpHttpServerConfig {
                name: "docs".to_string(),
                url: "https://docs.example/mcp".to_string(),
                client_id: Some("client-id".to_string()),
                client_secret_id: Some("mcp/docs-client-secret".to_string()),
                scopes: Some("read write".to_string()),
            },
        )
        .unwrap();

        let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let docs = &saved["mcpServers"]["docs"];
        assert_eq!(docs["transport"], json!("http"));
        assert_eq!(docs["url"], json!("https://docs.example/mcp"));
        assert_eq!(docs["auth"]["mode"], json!("byo"));
        assert_eq!(docs["auth"]["client_id"], json!("client-id"));
        assert_eq!(
            docs["auth"]["client_secret_id"],
            json!("mcp/docs-client-secret")
        );
        assert_eq!(docs["auth"]["scopes"], json!("read write"));
        assert!(docs.get("clientSecret").is_none());
        assert!(docs.get("command").is_none());
        assert_eq!(docs["protocolMode"], json!("rc"));
        assert_eq!(saved["items"][0]["server"], json!("github"));
    }

    #[test]
    fn upsert_http_server_trims_name_and_url_before_persisting() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");

        upsert_http_server_at(
            &path,
            &McpHttpServerConfig {
                name: " docs ".to_string(),
                url: " https://docs.example/mcp ".to_string(),
                client_id: None,
                client_secret_id: None,
                scopes: None,
            },
        )
        .unwrap();

        let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert!(saved["mcpServers"].get(" docs ").is_none());
        assert_eq!(
            saved["mcpServers"]["docs"]["url"],
            json!("https://docs.example/mcp")
        );
    }

    #[test]
    fn upsert_stdio_server_writes_command_args_and_env() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");

        let mut env = BTreeMap::new();
        env.insert("WEATHER_API_KEY".to_string(), "abc123".to_string());
        upsert_stdio_server_at(
            &path,
            &McpStdioServerConfig {
                name: "weather".to_string(),
                command: "python3".to_string(),
                args: vec!["-u".to_string(), "server.py".to_string()],
                env,
            },
        )
        .unwrap();

        let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let weather = &saved["mcpServers"]["weather"];
        assert_eq!(weather["command"], json!("python3"));
        assert_eq!(weather["args"], json!(["-u", "server.py"]));
        assert_eq!(weather["env"]["WEATHER_API_KEY"], json!("abc123"));
        assert!(weather.get("url").is_none());
        assert!(weather.get("transport").is_none());
    }

    #[test]
    fn upsert_project_stdio_server_writes_shared_repo_config() {
        let dir = tempfile::TempDir::new().unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(&project).unwrap();
        let path = upsert_project_stdio_server(
            project.to_str().unwrap(),
            &McpStdioServerConfig {
                name: "repo-tools".to_string(),
                command: "harn".to_string(),
                args: vec![
                    "serve".to_string(),
                    "mcp".to_string(),
                    ".burin/tools/repo-tools/server.harn".to_string(),
                ],
                env: BTreeMap::new(),
            },
        )
        .unwrap();

        assert_eq!(path, project.join(".burin/mcp.json"));
        let saved: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        assert_eq!(saved["mcpServers"]["repo-tools"]["command"], json!("harn"));
        assert_eq!(
            saved["mcpServers"]["repo-tools"]["args"],
            json!(["serve", "mcp", ".burin/tools/repo-tools/server.harn"])
        );
    }

    #[test]
    fn upsert_stdio_server_strips_http_only_keys_when_converting() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");
        std::fs::write(
            &path,
            r#"{ "mcpServers": { "svc": { "transport": "http", "url": "https://svc/mcp",
              "auth": { "mode": "byo", "client_id": "x" } } } }"#,
        )
        .unwrap();

        upsert_stdio_server_at(
            &path,
            &McpStdioServerConfig {
                name: "svc".to_string(),
                command: "./svc".to_string(),
                args: vec![],
                env: BTreeMap::new(),
            },
        )
        .unwrap();

        let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let svc = &saved["mcpServers"]["svc"];
        assert_eq!(svc["command"], json!("./svc"));
        assert_eq!(svc["args"], json!([]));
        assert!(svc.get("url").is_none());
        assert!(svc.get("transport").is_none());
        assert!(svc.get("auth").is_none());
    }

    #[test]
    fn stdio_server_display_command_joins_command_and_args() {
        let config = McpStdioServerConfig {
            name: "weather".to_string(),
            command: "python3".to_string(),
            args: vec!["-u".to_string(), "server.py".to_string()],
            env: BTreeMap::new(),
        };
        assert_eq!(config.display_command(), "python3 -u server.py");
    }

    #[test]
    fn validate_stdio_server_requires_name_and_command() {
        assert!(upsert_stdio_server_at(
            Path::new("/dev/null/never"),
            &McpStdioServerConfig {
                name: "  ".to_string(),
                command: "python3".to_string(),
                args: vec![],
                env: BTreeMap::new(),
            },
        )
        .is_err());
        assert!(upsert_stdio_server_at(
            Path::new("/dev/null/never"),
            &McpStdioServerConfig {
                name: "weather".to_string(),
                command: "   ".to_string(),
                args: vec![],
                env: BTreeMap::new(),
            },
        )
        .is_err());
    }

    #[test]
    fn configured_servers_ignore_legacy_servers_key() {
        let doc = json!({
            "servers": {
                "legacy": { "transport": "streamable-http", "url": "https://legacy.example/mcp" }
            }
        });

        assert!(configured_servers_from_doc(&doc, McpServerScope::User).is_empty());
    }

    #[test]
    fn configured_servers_capture_auth_and_scope() {
        let doc = json!({
            "mcpServers": {
                "docs": {
                    "transport": "http",
                    "url": "https://docs.example/mcp",
                    "auth": { "mode": "byo", "client_id": "abc" }
                },
                "local": { "command": "node", "args": ["server.js"] }
            }
        });

        let mut servers = configured_servers_from_doc(&doc, McpServerScope::Project);
        servers.sort_by(|a, b| a.name.cmp(&b.name));
        assert_eq!(servers.len(), 2);
        assert_eq!(servers[0].name, "docs");
        assert!(servers[0].has_auth);
        assert_eq!(servers[0].scope, McpServerScope::Project);
        assert_eq!(servers[0].url.as_deref(), Some("https://docs.example/mcp"));
        assert_eq!(servers[1].name, "local");
        assert!(!servers[1].has_auth);
        assert_eq!(servers[1].url, None);
    }

    #[test]
    fn remove_user_server_drops_entry_and_items() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("mcp.json");
        std::fs::write(
            &path,
            serde_json::to_vec(&json!({
                "schemaVersion": 1,
                "defaultEnabled": true,
                "mcpServers": {
                    "docs": { "transport": "http", "url": "https://docs.example/mcp" },
                    "keep": { "transport": "http", "url": "https://keep.example/mcp" }
                },
                "items": [
                    { "server": "docs", "kind": "tool", "name": "search", "enabled": false },
                    { "server": "keep", "kind": "tool", "name": "list", "enabled": false }
                ]
            }))
            .unwrap(),
        )
        .unwrap();

        assert!(remove_user_server_at(&path, "docs").unwrap());
        let saved: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert!(saved["mcpServers"].get("docs").is_none());
        assert!(saved["mcpServers"].get("keep").is_some());
        let items = saved["items"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["server"], json!("keep"));

        // Removing a missing server is an idempotent no-op.
        assert!(!remove_user_server_at(&path, "docs").unwrap());
    }

    #[test]
    fn render_server_list_reports_scope_and_auth() {
        let user_path = Path::new("/tmp/mcp.json");
        let rendered = render_server_list(
            &[
                McpConfiguredServer {
                    name: "docs".to_string(),
                    transport: "http".to_string(),
                    url: Some("https://docs.example/mcp".to_string()),
                    has_auth: true,
                    scope: McpServerScope::User,
                },
                McpConfiguredServer {
                    name: "local".to_string(),
                    transport: "stdio".to_string(),
                    url: None,
                    has_auth: false,
                    scope: McpServerScope::Project,
                },
            ],
            user_path,
        );
        assert!(rendered.contains("Configured MCP servers (2)"));
        assert!(rendered.contains("docs"));
        assert!(rendered.contains("https://docs.example/mcp"));
        assert!(rendered.contains("oauth"));
        assert!(rendered.contains("(stdio command)"));
        assert!(rendered.contains("project"));
    }

    #[test]
    fn render_server_list_empty_guides_the_user() {
        let rendered = render_server_list(&[], Path::new("/tmp/mcp.json"));
        assert!(rendered.contains("No MCP servers configured"));
        assert!(rendered.contains("/mcp add-http"));
    }
}
