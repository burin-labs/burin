//! MCP catalog, authorization, and credential prompts.
//!
//! Harn hosts MCP; these are the client-side requests and the state the
//! picker renders while they are in flight.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::McpClientSecretStore;
use burin_tui_state::Overlay;
use burin_tui_util::mcp_config;
use burin_tui_widgets::{ListPicker, PickerItem};
use serde_json::Value;

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct McpPickerEntry {
    pub server: String,
    pub kind: mcp_config::McpItemKind,
    pub name: String,
    pub title: Option<String>,
    pub description: Option<String>,
    pub enabled: bool,
}

impl McpPickerEntry {
    pub fn decision(&self, enabled: bool) -> mcp_config::McpItemDecision {
        mcp_config::McpItemDecision {
            server: self.server.clone(),
            kind: self.kind,
            name: self.name.clone(),
            enabled,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingMcpAuth {
    pub server: String,
    pub resource: String,
    pub scope: Option<String>,
}

type McpAuthOptions = (Option<String>, Option<String>, Option<String>);

pub(crate) fn mcp_picker_items(entries: &[McpPickerEntry]) -> Vec<PickerItem> {
    entries
        .iter()
        .enumerate()
        .map(|(index, entry)| {
            let state = if entry.enabled { "on" } else { "off" };
            let display = entry.title.as_deref().unwrap_or(&entry.name);
            let label = format!("[{state}] {} {}:{}", entry.server, entry.kind, display);
            let detail = entry
                .description
                .clone()
                .unwrap_or_else(|| entry.name.clone());
            PickerItem::with_detail(index.to_string(), label, detail)
        })
        .collect()
}

impl App {
    /// Request the effective MCP catalog from Harn. The client supplies only
    /// persisted `mcp.json` documents; Harn owns catalog projection.
    pub fn request_mcp_catalog(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let params = mcp_config::load_catalog_request(&self.project_root)?;
        let id = transport
            .request(burin_tui_protocol::method::MCP_CATALOG, params)
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to request MCP catalog: {error}",
                    error = error
                )
            })?;
        self.pending_mcp_catalog_request_id = Some(id);
        self.set_ui_notice(Some("Loading MCP catalog from harn.".to_string()));
        Ok(())
    }

    /// Start Harn-owned OAuth authorization for an MCP server URL/resource.
    pub fn request_mcp_authorize(
        &mut self,
        transport: &dyn AcpClientTransport,
        url: &str,
        scope: Option<&str>,
    ) -> Result<(), String> {
        self.start_mcp_authorize(transport, url, scope, None, None)?;
        self.set_ui_notice(Some("Requesting MCP auth URL from harn.".to_string()));
        Ok(())
    }

    pub fn request_mcp_authorize_with_credentials(
        &mut self,
        transport: &dyn AcpClientTransport,
        url: &str,
        scope: Option<&str>,
        client_id: Option<&str>,
        client_secret: Option<&str>,
    ) -> Result<(), String> {
        self.start_mcp_authorize(transport, url, scope, client_id, client_secret)?;
        self.set_ui_notice(Some("Requesting MCP auth URL from harn.".to_string()));
        Ok(())
    }

    pub fn request_configured_mcp_authorize(
        &mut self,
        transport: &dyn AcpClientTransport,
        server_name: &str,
    ) -> Result<(), String> {
        let Some(config) =
            mcp_config::configured_http_authorization(&self.project_root, server_name)?
        else {
            return Err(format!(
                "No HTTP MCP URL found for '{server_name}' in mcp.json. \
                 Pass a URL or add the server to ~/.burin/mcp.json."
            ));
        };
        let client_secret = self.mcp_client_secret(config.client_secret_id.as_deref())?;
        self.request_mcp_authorize_with_credentials(
            transport,
            &config.url,
            config.scopes.as_deref(),
            config.client_id.as_deref(),
            client_secret.as_deref(),
        )
    }

    fn start_mcp_authorize(
        &mut self,
        transport: &dyn AcpClientTransport,
        url: &str,
        scope: Option<&str>,
        client_id: Option<&str>,
        client_secret: Option<&str>,
    ) -> Result<(), String> {
        let mut params = serde_json::json!({ "url": url });
        if let Some(scope) = scope.filter(|scope| !scope.trim().is_empty()) {
            params["scope"] = serde_json::json!(scope);
        }
        if let Some(client_id) = client_id.filter(|client_id| !client_id.trim().is_empty()) {
            params["clientId"] = serde_json::json!(client_id);
        }
        if let Some(client_secret) =
            client_secret.filter(|client_secret| !client_secret.trim().is_empty())
        {
            params["clientSecret"] = serde_json::json!(client_secret);
        }
        let id = transport
            .request(burin_tui_protocol::method::MCP_AUTHORIZE, params)
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to start MCP auth: {error}",
                    error = error
                )
            })?;
        self.pending_mcp_authorize_request_id = Some(id);
        Ok(())
    }

    fn mcp_client_secret(&self, secret_id: Option<&str>) -> Result<Option<String>, String> {
        match secret_id {
            Some(secret_id) => McpClientSecretStore::new(&self.project_root)
                .get_client_secret(secret_id)
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "Could not read MCP client secret reference {secret_id}: {error}",
                        error = error,
                        secret_id = secret_id
                    )
                }),
            None => Ok(None),
        }
    }

    fn configured_mcp_auth_options(
        &self,
        server_name: &str,
        fallback_scope: Option<&str>,
    ) -> Result<McpAuthOptions, String> {
        let Some(config) =
            mcp_config::configured_http_authorization(&self.project_root, server_name)?
        else {
            return Ok((fallback_scope.map(ToString::to_string), None, None));
        };
        let scope = fallback_scope
            .filter(|scope| !scope.trim().is_empty())
            .map(ToString::to_string)
            .or(config.scopes);
        let client_secret = self.mcp_client_secret(config.client_secret_id.as_deref())?;
        Ok((scope, config.client_id, client_secret))
    }

    /// Forward a captured OAuth redirect back to Harn for token exchange.
    pub fn request_mcp_oauth_callback(
        &mut self,
        transport: &dyn AcpClientTransport,
        redirect_url: &str,
    ) -> Result<(), String> {
        let id = transport
            .request(
                burin_tui_protocol::method::MCP_OAUTH_CALLBACK,
                serde_json::json!({ "redirectUrl": redirect_url }),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to send MCP auth callback: {error}",
                    error = error
                )
            })?;
        self.pending_mcp_callback_request_id = Some(id);
        self.set_ui_notice(Some("Completing MCP auth in harn.".to_string()));
        Ok(())
    }

    pub fn queue_mcp_auth(&mut self, auth: PendingMcpAuth) {
        self.queued_mcp_auth = Some(auth);
    }

    pub fn queue_mcp_catalog_refresh(&mut self) {
        self.queued_mcp_catalog_refresh = true;
    }

    pub fn request_queued_mcp_catalog_refresh(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if !self.queued_mcp_catalog_refresh || self.pending_mcp_catalog_request_id.is_some() {
            return Ok(());
        }
        self.queued_mcp_catalog_refresh = false;
        self.request_mcp_catalog(transport)
    }

    pub fn request_queued_mcp_auth(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if self.pending_mcp_authorize_request_id.is_some() {
            return Ok(());
        }
        let Some(auth) = self.queued_mcp_auth.take() else {
            return Ok(());
        };
        let (scope, client_id, client_secret) =
            self.configured_mcp_auth_options(&auth.server, auth.scope.as_deref())?;
        self.start_mcp_authorize(
            transport,
            &auth.resource,
            scope.as_deref(),
            client_id.as_deref(),
            client_secret.as_deref(),
        )?;
        self.set_ui_notice(Some(format!(
            "MCP auth required for {}; requesting auth URL from harn.",
            auth.server
        )));
        Ok(())
    }

    pub fn handle_mcp_response(&mut self, id: &Value, result: &Value) -> bool {
        let Some(id) = id.as_u64() else {
            return false;
        };
        if self.pending_mcp_catalog_request_id == Some(id) {
            self.pending_mcp_catalog_request_id = None;
            match mcp_config::parse_catalog(result) {
                Ok(catalog) => {
                    self.replace_mcp_catalog(catalog);
                    self.set_ui_notice(Some(format!(
                        "MCP catalog: {} item(s).",
                        self.mcp_picker_entries.len()
                    )));
                }
                Err(error) => self.set_ui_notice_sticky(Some(error)),
            }
            return true;
        }
        if self.pending_mcp_authorize_request_id == Some(id) {
            self.pending_mcp_authorize_request_id = None;
            let Some(url) = result.get("authorizeUrl").and_then(Value::as_str) else {
                self.set_ui_notice(Some(
                    "MCP auth response did not include authorizeUrl.".to_string(),
                ));
                return true;
            };
            let prefix = if open_url(url) {
                "Opened browser for MCP auth"
            } else {
                "MCP auth URL"
            };
            self.set_ui_notice(Some(format!("{prefix}: {url}")));
            return true;
        }
        if self.pending_mcp_callback_request_id == Some(id) {
            self.pending_mcp_callback_request_id = None;
            self.set_ui_notice(Some("MCP authorization completed.".to_string()));
            return true;
        }
        false
    }

    pub fn handle_mcp_error(&mut self, id: &Value, message: &str) -> bool {
        let Some(id) = id.as_u64() else {
            return false;
        };
        if self.pending_mcp_catalog_request_id == Some(id) {
            self.pending_mcp_catalog_request_id = None;
            self.set_ui_notice_sticky(Some(format!("MCP catalog error: {message}")));
            return true;
        }
        if self.pending_mcp_authorize_request_id == Some(id) {
            self.pending_mcp_authorize_request_id = None;
            self.set_ui_notice_sticky(Some(format!("MCP auth error: {message}")));
            return true;
        }
        if self.pending_mcp_callback_request_id == Some(id) {
            self.pending_mcp_callback_request_id = None;
            self.set_ui_notice_sticky(Some(format!("MCP auth callback error: {message}")));
            return true;
        }
        false
    }

    fn replace_mcp_catalog(&mut self, catalog: mcp_config::McpCatalog) {
        self.mcp_picker_entries = catalog
            .servers
            .into_iter()
            .flat_map(|server| {
                server.items.into_iter().map(move |item| McpPickerEntry {
                    server: server.name.clone(),
                    kind: item.kind,
                    name: item.name,
                    title: item.title,
                    description: item.description,
                    enabled: item.enabled,
                })
            })
            .collect();
        if self.ui.overlay() == Overlay::McpPicker {
            self.picker = Some(ListPicker::new(mcp_picker_items(&self.mcp_picker_entries)));
        }
    }

    pub fn selected_mcp_entry(&self) -> Option<McpPickerEntry> {
        let picker = self.picker.as_ref()?;
        let selected = picker.selected()?;
        let index = selected.id.parse::<usize>().ok()?;
        self.mcp_picker_entries.get(index).cloned()
    }

    pub fn begin_mcp_client_secret_entry(&mut self, server: mcp_config::McpHttpServerConfig) {
        self.pending_credential_entry = Some(PendingCredentialEntry {
            target: PendingCredentialTarget::McpClientSecret { server },
        });
        self.composer.clear();
        self.composer_menu = None;
    }
}
