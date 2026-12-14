//! Client-side consumption of Harn's canonical MCP server preset catalog.
//!
//! The catalog itself is Harn-owned (`harn_vm::mcp_presets`, bundled from
//! `mcp_presets.toml`), re-exported through `burin_tui_engine::mcp_presets` so
//! this crate reads the exact same source of truth the macOS GUI renders — no
//! parallel client list to drift. This module only adds the thin, testable glue
//! the TUI needs on top of that data: resolving a user-typed name, detecting a
//! natural-language mention, mapping a preset to an `mcp.json` entry, and
//! rendering the catalog and a jargon-free "how to connect" hint.

use std::collections::BTreeSet;

use burin_tui_engine::mcp_presets::{
    presets, McpPreset, PlaceholderTarget, PresetAuthKind, PresetPlaceholder, PresetTransport,
};
use burin_tui_util::mcp_config::{McpHttpServerConfig, McpStdioServerConfig};

/// Resolve a user-typed query (`linear`, `Linear`, `git`) to a preset: exact
/// `id`, then exact case-insensitive `name`, then a unique substring match on
/// `id`/`name`. `None` when nothing matches or a substring is ambiguous.
pub fn resolve(query: &str) -> Option<&'static McpPreset> {
    let query = query.trim().to_ascii_lowercase();
    if query.is_empty() {
        return None;
    }
    let all = presets();
    if let Some(exact) = all
        .iter()
        .find(|preset| preset.id.eq_ignore_ascii_case(&query))
    {
        return Some(exact);
    }
    if let Some(named) = all
        .iter()
        .find(|preset| preset.name.eq_ignore_ascii_case(&query))
    {
        return Some(named);
    }
    let mut matches = all.iter().filter(|preset| {
        preset.id.to_ascii_lowercase().contains(&query)
            || preset.name.to_ascii_lowercase().contains(&query)
    });
    let first = matches.next()?;
    // Ambiguous substring (e.g. two servers share it) → refuse to guess.
    if matches.next().is_some() {
        return None;
    }
    Some(first)
}

/// Detect well-known servers named in a natural-language prompt. Deliberately
/// conservative: it fires only when the message also contains the word "mcp"
/// (the explicit-intent signal from a request like "use Linear MCP to …"), and
/// only matches a preset `id`/`name` on a whole-word boundary so a stray
/// substring never triggers a spurious connect prompt. Returns each matched
/// preset at most once, in catalog order.
pub fn detect_mentions(text: &str) -> Vec<&'static McpPreset> {
    let tokens: BTreeSet<String> = text
        .to_ascii_lowercase()
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|token| !token.is_empty())
        .map(str::to_string)
        .collect();
    if !tokens.contains("mcp") {
        return Vec::new();
    }
    presets()
        .iter()
        .filter(|preset| {
            tokens.contains(&preset.id.to_ascii_lowercase())
                || tokens.contains(&preset.name.to_ascii_lowercase())
        })
        .collect()
}

/// The `mcp.json` stdio entry for a stdio preset (`None` for HTTP presets).
/// Required env placeholders are seeded as empty strings so the entry is
/// well-formed and the user can see exactly which secrets to fill.
pub fn stdio_config(preset: &McpPreset) -> Option<McpStdioServerConfig> {
    if preset.transport != PresetTransport::Stdio {
        return None;
    }
    let mut config = McpStdioServerConfig {
        name: preset.id.clone(),
        command: preset.command.clone(),
        args: preset.args.clone(),
        ..Default::default()
    };
    for placeholder in &preset.placeholders {
        if placeholder.target == PlaceholderTarget::Env {
            config.env.insert(placeholder.key.clone(), String::new());
        }
    }
    Some(config)
}

/// The `mcp.json` HTTP entry for an HTTP preset (`None` for stdio presets).
/// Auth stays Harn-owned: no client id/secret is written, so Harn's OAuth
/// (CIMD/DCR + PKCE) drives sign-in; only the preset's suggested scopes carry
/// through.
pub fn http_config(preset: &McpPreset) -> Option<McpHttpServerConfig> {
    if preset.transport != PresetTransport::Http {
        return None;
    }
    Some(McpHttpServerConfig {
        name: preset.id.clone(),
        url: preset.url.clone(),
        client_id: None,
        client_secret_id: None,
        scopes: preset.oauth_scopes.clone(),
    })
}

/// Required env placeholders (secrets the user must supply before the server
/// works), in declaration order. Empty when the preset needs no secrets.
pub fn required_env_placeholders(preset: &McpPreset) -> Vec<&PresetPlaceholder> {
    preset
        .placeholders
        .iter()
        .filter(|placeholder| placeholder.required && placeholder.target == PlaceholderTarget::Env)
        .collect()
}

/// A short, jargon-free sentence telling the user what happens next after a
/// preset is added, tuned to how it authenticates.
pub fn connect_hint(preset: &McpPreset) -> String {
    match preset.auth_kind {
        PresetAuthKind::Oauth => burin_tui_util::localized_format!("Starting sign-in for {} — approve it in your browser and I'll use it on your next message.",
            preset.name),
        PresetAuthKind::ApiToken => {
            let secrets = required_env_placeholders(preset)
                .iter()
                .map(|placeholder| placeholder.label.clone())
                .collect::<Vec<_>>();
            if secrets.is_empty() {
                burin_tui_util::localized_format!("{} is ready to use.", preset.name)
            } else {
                burin_tui_util::localized_format!("{} needs a credential first: set {} in its `env` (in mcp.json), then it's ready.",
                    preset.name,
                    secrets.join(", "))
            }
        }
        PresetAuthKind::None => burin_tui_util::localized_format!("{} is ready to use — no sign-in needed.", preset.name),
    }
}

/// Render the preset catalog as a compact, CLI-readable table for `/mcp
/// presets`. Works headless (no overlay), like `/mcp list`.
pub fn render_catalog() -> String {
    let all = presets();
    if all.is_empty() {
        return "No MCP server presets are available.".to_string();
    }
    let id_width = all
        .iter()
        .map(|preset| preset.id.len())
        .max()
        .unwrap_or(4)
        .max(4);
    let mut lines = vec![format!("Well-known MCP servers ({}):", all.len())];
    for preset in all {
        let auth = match preset.auth_kind {
            PresetAuthKind::Oauth => "sign-in",
            PresetAuthKind::ApiToken => "api token",
            PresetAuthKind::None => "no auth",
        };
        let transport = match preset.transport {
            PresetTransport::Http => "remote",
            PresetTransport::Stdio => "local",
        };
        lines.push(format!(
            "  {:<width$}  {:<6}  {:<9}  {}",
            preset.id,
            transport,
            auth,
            preset.description,
            width = id_width
        ));
    }
    lines.push(String::new());
    lines.push(
        burin_tui_util::localization::translate("Connect one with `/mcp add <name>`.").to_string(),
    );
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn http_preset() -> &'static McpPreset {
        presets()
            .iter()
            .find(|preset| preset.transport == PresetTransport::Http)
            .expect("canonical Harn catalog must expose an HTTP preset")
    }

    #[test]
    fn resolve_matches_id_case_insensitively() {
        let preset = http_preset();
        for query in [
            preset.id.clone(),
            preset.id.to_ascii_uppercase(),
            format!("  {} ", preset.id),
        ] {
            assert_eq!(
                resolve(&query).map(|found| found.id.as_str()),
                Some(preset.id.as_str())
            );
        }
    }

    #[test]
    fn resolve_rejects_unknown() {
        assert!(resolve("definitely-not-a-server").is_none());
        assert!(resolve("").is_none());
    }

    #[test]
    fn detect_mentions_requires_mcp_word() {
        let preset = http_preset();
        assert!(detect_mentions(&format!("update the {} page", preset.name)).is_empty());
        let hits = detect_mentions(&format!("Use {} MCP to fetch the roadmap", preset.name));
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].id, preset.id);
    }

    #[test]
    fn detect_mentions_is_whole_word() {
        let preset = http_preset();
        assert!(detect_mentions(&format!("the {}suffix mcp budget", preset.id)).is_empty());
    }

    #[test]
    fn http_preset_maps_to_http_config_without_secrets() {
        let preset = http_preset();
        let config = http_config(preset).expect("http config");
        assert_eq!(config.name, preset.id);
        assert!(config.url.starts_with("https://"));
        assert!(config.client_id.is_none());
        assert!(config.client_secret_id.is_none());
        assert!(stdio_config(preset).is_none());
    }

    #[test]
    fn stdio_preset_maps_to_stdio_config_with_env_slots() {
        let github = resolve("github").expect("github preset");
        let config = stdio_config(github).expect("stdio config");
        assert_eq!(config.name, "github");
        assert!(!config.command.is_empty());
        // Its required PAT placeholder is seeded as an empty env slot.
        assert!(config.env.contains_key("GITHUB_PERSONAL_ACCESS_TOKEN"));
        assert!(http_config(github).is_none());
    }

    #[test]
    fn render_catalog_lists_known_servers() {
        let rendered = render_catalog();
        let catalog = presets();
        assert!(
            !catalog.is_empty(),
            "canonical Harn catalog must not be empty"
        );
        for preset in catalog {
            assert!(
                rendered.contains(&preset.id),
                "missing preset {}",
                preset.id
            );
        }
        assert!(rendered.contains("/mcp add"));
    }
}
