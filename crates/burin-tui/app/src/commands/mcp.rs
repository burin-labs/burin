//! `/mcp` — listing, adding, removing, and installing preset servers.
//!
//! Split out of the former 2975-line `commands/mod.rs`; dispatch still
//! enters through [`super::AppCommandContext`].

use burin_tui_commands::CommandResult;
use burin_tui_host::McpClientSecretStore;
use burin_tui_state::Overlay as UiOverlay;
use burin_tui_util::mcp_config;

use super::util::env_var_name_is_safe;

use super::*;

impl AppCommandContext<'_> {
    pub(super) fn mcp_action(&mut self, args: &[String]) -> CommandResult {
        let subcommand = args.first().map(String::as_str).unwrap_or("status");
        match subcommand {
            "list" | "ls" | "servers" => self.list_mcp_servers(),
            "remove" | "rm" | "delete" => self.remove_mcp_server(args),
            "status" | "catalog" | "refresh" => {
                self.app.open_overlay(UiOverlay::McpPicker);
                self.app.request_mcp_catalog(self.transport)?;
                Ok(None)
            }
            "auth" => {
                let Some(target) = args.get(1) else {
                    return Ok(Some(
                        burin_tui_util::localization::translate("Usage: /mcp auth <server-or-url>")
                            .to_string(),
                    ));
                };
                if target.starts_with("http://") || target.starts_with("https://") {
                    self.app
                        .request_mcp_authorize(self.transport, target, None)?;
                } else {
                    self.app
                        .request_configured_mcp_authorize(self.transport, target)?;
                }
                Ok(None)
            }
            "callback" | "oauth-callback" => {
                let redirect_url = args.get(1..).map(|tail| tail.join(" ")).unwrap_or_default();
                if redirect_url.trim().is_empty() {
                    return Ok(Some(
                        burin_tui_util::localization::translate(
                            "Usage: /mcp callback <redirect-url-with-code-and-state>",
                        )
                        .to_string(),
                    ));
                }
                self.app
                    .request_mcp_oauth_callback(self.transport, redirect_url.trim())?;
                Ok(None)
            }
            "enable" | "disable" => self.set_mcp_item(args, subcommand == "enable"),
            "add-http" | "add_http" => self.add_mcp_http_server(args),
            "add-stdio" | "add_stdio" => self.add_mcp_stdio_server(args),
            "add" | "connect" => self.add_mcp_server(args),
            "presets" | "catalog-presets" => self.list_mcp_presets(),
            _ => Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp list | /mcp status | /mcp presets | \
                 /mcp add <name> (a well-known server from /mcp presets) | \
                 /mcp add-stdio [--project] <server> <command> [args...] | \
                 /mcp add-http <server> <url> [advanced OAuth flags] | \
                 /mcp auth <server-or-url> | /mcp callback <redirect-url> | \
                 /mcp enable|disable <server> <kind> <name> | /mcp remove <server>",
                )
                .to_string(),
            )),
        }
    }

    /// `/mcp list` — inline, CLI-readable inventory of the `mcp.json`-configured
    /// servers (transport, endpoint, scope, OAuth). Unlike `/mcp status`, which
    /// opens the interactive picker overlay and fetches the live catalog from
    /// Harn, this renders synchronously and works in headless/eval surfaces
    /// where overlays do not draw.
    pub(super) fn list_mcp_servers(&mut self) -> CommandResult {
        let servers = mcp_config::configured_servers(&self.app.project_root)?;
        let user_path = mcp_config::user_mcp_config_path()?;
        Ok(Some(mcp_config::render_server_list(&servers, &user_path)))
    }

    /// `/mcp remove <server>` — delete a server from `~/.burin/mcp.json` and
    /// drop its allowlist decisions. Project-overlay and first-party
    /// (`harn.toml`) servers are not written here, so removal targets only the
    /// user config; the message tells the user when nothing matched.
    pub(super) fn remove_mcp_server(&mut self, args: &[String]) -> CommandResult {
        let Some(name) = args
            .get(1)
            .map(|name| name.trim())
            .filter(|name| !name.is_empty())
        else {
            return Ok(Some(
                burin_tui_util::localization::translate("Usage: /mcp remove <server>").to_string(),
            ));
        };
        let (path, removed) = mcp_config::remove_user_server(name)?;
        if !removed {
            return Ok(Some(burin_tui_util::localized_format!("No user MCP server named {name} in {}. Project-overlay and first-party (harn.toml) servers cannot be removed here.",
                path.display(), name = name)));
        }
        self.app.request_mcp_catalog(self.transport)?;
        Ok(Some(burin_tui_util::localized_format!(
            "Removed MCP server {name} from {}.",
            path.display(),
            name = name
        )))
    }

    pub(super) fn add_mcp_http_server(&mut self, args: &[String]) -> CommandResult {
        let parsed = parse_mcp_add_http(args)?;
        if let Some(secret_env) = parsed.client_secret_env.as_deref() {
            let secret = std::env::var(secret_env)
                .ok()
                .filter(|value| !value.trim().is_empty())
                .ok_or_else(|| {
                    burin_tui_util::localized_format!(
                        "Environment variable {secret_env} is not set.",
                        secret_env = secret_env
                    )
                })?;
            let secret_id = parsed.server.client_secret_id.as_deref().ok_or_else(|| {
                burin_tui_util::localization::translate("OAuth client secret id was not resolved.")
                    .to_string()
            })?;
            McpClientSecretStore::new(&self.app.project_root)
                .set_client_secret(secret_id, &secret)
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "Could not store MCP client secret: {error}",
                        error = error
                    )
                })?;
            let path = mcp_config::upsert_user_http_server(&parsed.server)?;
            self.app.request_mcp_catalog(self.transport)?;
            return Ok(Some(burin_tui_util::localized_format!(
                "Added MCP HTTP server {} in {}; stored OAuth client secret as {}.",
                parsed.server.name,
                path.display(),
                secret_id
            )));
        }

        if parsed.hidden_secret_entry {
            self.app
                .begin_mcp_client_secret_entry(parsed.server.clone());
            let secret_id = parsed
                .server
                .client_secret_id
                .as_deref()
                .unwrap_or("mcp/<server>-client-secret");
            return Ok(Some(burin_tui_util::localized_format!("Enter OAuth client secret for {} in the composer; input is hidden. Press Enter to store as {} or Esc to cancel.",
                parsed.server.name, secret_id)));
        }

        let path = mcp_config::upsert_user_http_server(&parsed.server)?;
        self.app.request_mcp_catalog(self.transport)?;
        Ok(Some(burin_tui_util::localized_format!(
            "Added MCP HTTP server {} in {}.",
            parsed.server.name,
            path.display()
        )))
    }

    /// `/mcp add-stdio [--project] <name> <command> [args...]` — register a local MCP server
    /// Harn launches as a child process. Because the command runs code on the
    /// user's machine, the confirmation echoes the exact command line verbatim
    /// (the MCP 2025-11-25 stdio-consent requirement). The server is written
    /// `lazy`, so Harn connects it the first time a tool is reached — the next
    /// turn can use it with no restart.
    pub(super) fn add_mcp_stdio_server(&mut self, args: &[String]) -> CommandResult {
        let project_scoped = args.get(1).is_some_and(|value| value == "--project");
        let offset = usize::from(project_scoped);
        let name = args
            .get(1 + offset)
            .map(|value| value.trim())
            .unwrap_or_default();
        let command = args
            .get(2 + offset)
            .map(|value| value.trim())
            .unwrap_or_default();
        if name.is_empty() || command.is_empty() {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp add-stdio [--project] <server> <command> [args...]",
                )
                .to_string(),
            ));
        }
        let config = mcp_config::McpStdioServerConfig {
            name: name.to_string(),
            command: command.to_string(),
            args: args
                .get((3 + offset)..)
                .map(<[String]>::to_vec)
                .unwrap_or_default(),
            env: std::collections::BTreeMap::new(),
        };
        let path = if project_scoped {
            mcp_config::upsert_project_stdio_server(&self.app.project_root, &config)?
        } else {
            mcp_config::upsert_user_stdio_server(&config)?
        };
        self.app.request_mcp_catalog(self.transport)?;
        let scope = if project_scoped {
            burin_tui_util::localization::translate("repository")
        } else {
            burin_tui_util::localization::translate("user")
        };
        Ok(Some(burin_tui_util::localized_format!("Added {scope} MCP server {name} in {}.\nIt runs this command on your machine: {}\nIt connects the first time a tool is used — no restart needed.",
            path.display(),
            config.display_command(), name = name, scope = scope)))
    }

    /// `/mcp add <name>` — connect a well-known server from Harn's preset
    /// catalog (`/mcp presets`). Remote presets are written and their sign-in is
    /// started immediately; local presets are written with their launch command
    /// echoed and any required credential named. Unknown names route the user to
    /// the explicit `add-http`/`add-stdio` forms.
    pub(super) fn add_mcp_server(&mut self, args: &[String]) -> CommandResult {
        let query = args.get(1..).map(|tail| tail.join(" ")).unwrap_or_default();
        let query = query.trim();
        if query.is_empty() {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp add <name> — a well-known server from `/mcp presets`.",
                )
                .to_string(),
            ));
        }
        if query.starts_with("http://") || query.starts_with("https://") {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "To add a custom remote server, use `/mcp add-http <name> <url>`.",
                )
                .to_string(),
            ));
        }
        let Some(preset) = crate::mcp_presets::resolve(query) else {
            return Ok(Some(burin_tui_util::localized_format!("No well-known server matches \"{query}\". Run `/mcp presets` to see the catalog, or add a custom server with `/mcp add-http <name> <url>` or `/mcp add-stdio <name> <command> [args...]`.", query = query)));
        };
        self.install_mcp_preset(preset)
    }

    /// Write a resolved preset into `mcp.json` and, for OAuth presets, kick off
    /// its sign-in. Shared by `/mcp add` and the natural-language connect card.
    pub(super) fn install_mcp_preset(
        &mut self,
        preset: &burin_tui_engine::mcp_presets::McpPreset,
    ) -> CommandResult {
        let hint = crate::mcp_presets::connect_hint(preset);
        if let Some(config) = crate::mcp_presets::http_config(preset) {
            let path = mcp_config::upsert_user_http_server(&config)?;
            self.app.request_mcp_catalog(self.transport)?;
            // OAuth presets: start sign-in now so the link surfaces this turn.
            if matches!(
                preset.auth_kind,
                burin_tui_engine::mcp_presets::PresetAuthKind::Oauth
            ) {
                self.app
                    .request_configured_mcp_authorize(self.transport, &preset.id)?;
            }
            return Ok(Some(burin_tui_util::localized_format!(
                "Added {} ({}) in {}.\n{hint}",
                preset.name,
                preset.description,
                path.display(),
                hint = hint
            )));
        }
        if let Some(config) = crate::mcp_presets::stdio_config(preset) {
            let command = config.display_command();
            let path = mcp_config::upsert_user_stdio_server(&config)?;
            self.app.request_mcp_catalog(self.transport)?;
            return Ok(Some(burin_tui_util::localized_format!(
                "Added {} ({}) in {}.\nIt runs this command on your machine: {command}\n{hint}",
                preset.name,
                preset.description,
                path.display(),
                command = command,
                hint = hint
            )));
        }
        Ok(Some(burin_tui_util::localized_format!(
            "Preset {} has no connectable transport.",
            preset.id
        )))
    }

    /// `/mcp presets` — the inline, headless-safe catalog of well-known servers
    /// (`/mcp add <name>` connects one). Reads Harn's canonical preset list.
    pub(super) fn list_mcp_presets(&mut self) -> CommandResult {
        Ok(Some(crate::mcp_presets::render_catalog()))
    }

    pub(super) fn set_mcp_item(&mut self, args: &[String], enabled: bool) -> CommandResult {
        let Some(server) = args.get(1) else {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp enable|disable <server> <tool|resource|prompt> <name>",
                )
                .to_string(),
            ));
        };
        let Some(kind) = args
            .get(2)
            .and_then(|raw| mcp_config::McpItemKind::parse(raw))
        else {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp enable|disable <server> <tool|resource|prompt> <name>",
                )
                .to_string(),
            ));
        };
        let name = args.get(3..).map(|tail| tail.join(" ")).unwrap_or_default();
        if name.trim().is_empty() {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Usage: /mcp enable|disable <server> <tool|resource|prompt> <name>",
                )
                .to_string(),
            ));
        }
        self.write_mcp_item(server, kind, name.trim(), enabled)
    }

    pub(super) fn write_mcp_item(
        &mut self,
        server: &str,
        kind: mcp_config::McpItemKind,
        name: &str,
        enabled: bool,
    ) -> CommandResult {
        let decision = mcp_config::McpItemDecision {
            server: server.to_string(),
            kind,
            name: name.to_string(),
            enabled,
        };
        let path = mcp_config::set_user_item_enabled(&decision)?;
        self.app.request_mcp_catalog(self.transport)?;
        let verb = if enabled { "Enabled" } else { "Disabled" };
        Ok(Some(burin_tui_util::localized_format!(
            "{verb} MCP {kind} {server}.{name} in {}.",
            path.display(),
            kind = kind,
            name = name,
            server = server,
            verb = verb
        )))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct McpAddHttpParsed {
    server: mcp_config::McpHttpServerConfig,
    client_secret_env: Option<String>,
    hidden_secret_entry: bool,
}

pub(super) fn parse_mcp_add_http(args: &[String]) -> Result<McpAddHttpParsed, String> {
    if args.len() < 3 {
        return Err(mcp_add_http_usage());
    }
    let name = args[1].trim();
    let url = args[2].trim();
    if name.is_empty() || name.starts_with("--") || url.is_empty() || url.starts_with("--") {
        return Err(mcp_add_http_usage());
    }

    let mut client_id: Option<String> = None;
    let mut client_secret_id: Option<String> = None;
    let mut client_secret_env: Option<String> = None;
    let mut hidden_secret_entry = false;
    let mut scopes: Option<String> = None;
    let mut index = 3;
    while index < args.len() {
        match args[index].as_str() {
            "--advanced" => index += 1,
            "--client-id" => {
                client_id = Some(flag_value_token(args, &mut index, "--client-id")?);
            }
            "--client-secret-id" => {
                client_secret_id = Some(flag_value_token(args, &mut index, "--client-secret-id")?);
            }
            "--client-secret-ref" => {
                client_secret_id = Some(flag_value_token(args, &mut index, "--client-secret-ref")?);
            }
            "--client-secret-env" => {
                let env_name = flag_value_token(args, &mut index, "--client-secret-env")?;
                if !env_var_name_is_safe(&env_name) {
                    return Err(burin_tui_util::localization::translate(
                        "Environment variable names must use A-Z, a-z, 0-9, and '_'.",
                    )
                    .to_string());
                }
                client_secret_env = Some(env_name);
            }
            "--client-secret" => {
                if args
                    .get(index + 1)
                    .is_some_and(|value| !value.starts_with("--"))
                {
                    return Err(
                        burin_tui_util::localization::translate("Inline MCP client secrets are refused; use --client-secret-env or --client-secret for hidden entry.")
                            .to_string(),
                    );
                }
                hidden_secret_entry = true;
                index += 1;
            }
            "--scope" => {
                scopes = Some(flag_value_token(args, &mut index, "--scope")?);
            }
            "--scopes" => {
                scopes = Some(flag_value_token(args, &mut index, "--scopes")?);
            }
            _ => return Err(mcp_add_http_usage()),
        }
    }

    if hidden_secret_entry && client_secret_env.is_some() {
        return Err(burin_tui_util::localization::translate(
            "Use either --client-secret or --client-secret-env, not both.",
        )
        .to_string());
    }
    if (hidden_secret_entry || client_secret_env.is_some()) && client_secret_id.is_none() {
        client_secret_id = Some(McpClientSecretStore::default_secret_id(name));
    }
    if client_secret_id.is_some()
        && client_id
            .as_deref()
            .is_none_or(|value| value.trim().is_empty())
    {
        return Err(burin_tui_util::localization::translate(
            "OAuth client ID is required when an MCP client secret is configured.",
        )
        .to_string());
    }

    Ok(McpAddHttpParsed {
        server: mcp_config::McpHttpServerConfig {
            name: name.to_string(),
            url: url.to_string(),
            client_id,
            client_secret_id,
            scopes,
        },
        client_secret_env,
        hidden_secret_entry,
    })
}

pub(super) fn flag_value_token(
    args: &[String],
    index: &mut usize,
    flag: &str,
) -> Result<String, String> {
    let value = args
        .get(*index + 1)
        .filter(|value| !value.trim().is_empty() && !value.starts_with("--"))
        .ok_or_else(|| {
            burin_tui_util::localized_format!("{flag} requires a value.", flag = flag)
        })?;
    *index += 2;
    Ok(value.clone())
}

pub(super) fn mcp_add_http_usage() -> String {
    burin_tui_util::localization::translate("Usage: /mcp add-http <server> <url> [--advanced] [--client-id <id>] [--client-secret-id <namespace/name>] [--client-secret-env <ENV_VAR> | --client-secret] [--scope <scopes>]").to_string()
}
