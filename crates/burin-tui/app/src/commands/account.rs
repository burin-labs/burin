//! Provider-credential command helpers: the credential store surface for
//! `/keys`, plus routing for the session input commands.

use serde_json::{Map, Value};

use burin_tui_host::{render_credential_listing, ProviderCredentialStore};
use burin_tui_util::format::format_bytes;

use burin_tui_commands::{CommandContext, CommandResult};

use super::tool_calls::copy_secret_to_clipboard;
use super::util::env_var_name_is_safe;
use super::AppCommandContext;

pub(super) fn keys_usage() -> String {
    burin_tui_util::localization::translate("Usage: /keys [list|status|get <provider>|delete <provider>|set <provider> [--from-env <ENV_VAR>]]. \
     /keys set without --from-env opens hidden entry; /keys get copies the stored secret to the clipboard. Inline secret values are refused.")
        .to_string()
}

fn key_set_from_env(args: &[String]) -> Result<(Vec<String>, Map<String, Value>), String> {
    let Some(provider) = args.get(1).filter(|provider| !provider.trim().is_empty()) else {
        return Err(keys_usage());
    };
    if args.len() != 4 || args.get(2).map(String::as_str) != Some("--from-env") {
        return Err(keys_usage());
    }
    let env_name = args.get(3).map(String::as_str).unwrap_or_default();
    if !env_var_name_is_safe(env_name) {
        return Err(burin_tui_util::localization::translate(
            "Environment variable names must use A-Z, a-z, 0-9, and '_'.",
        )
        .to_string());
    }
    let secret = std::env::var(env_name)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| {
            burin_tui_util::localized_format!(
                "Environment variable {env_name} is not set.",
                env_name = env_name
            )
        })?;

    let mut extra = Map::new();
    extra.insert("value".to_string(), Value::String(secret));
    Ok((
        vec![args[0].to_ascii_lowercase(), provider.to_string()],
        extra,
    ))
}

pub(super) fn interactive_keys_store_args(
    args: &[String],
) -> Result<(Vec<String>, Map<String, Value>), String> {
    let Some(action) = args.first().map(|arg| arg.to_ascii_lowercase()) else {
        return Ok((Vec::new(), Map::new()));
    };
    match action.as_str() {
        "list" | "status" if args.len() == 1 => Ok((vec![action], Map::new())),
        "delete" | "clear" | "remove" if args.len() == 2 => {
            Ok((vec![action, args[1].clone()], Map::new()))
        }
        "set" | "add" => key_set_from_env(args),
        "get" if args.len() == 2 => Ok((vec![action, args[1].clone()], Map::new())),
        "get" => {
            Err(burin_tui_util::localization::translate("Usage: /keys get <provider>").to_string())
        }
        _ => Err(keys_usage()),
    }
}

pub(super) fn hidden_key_entry_provider(args: &[String]) -> Result<Option<String>, String> {
    let Some(action) = args.first().map(|arg| arg.to_ascii_lowercase()) else {
        return Ok(None);
    };
    if action != "set" && action != "add" {
        return Ok(None);
    }
    if args.len() != 2 {
        return Ok(None);
    }
    let provider = args[1].trim();
    if provider.is_empty() || provider.starts_with("--") {
        return Err(keys_usage());
    }
    Ok(Some(provider.to_string()))
}

pub(super) fn run_interactive_keys(
    args: &[String],
    extra: &Map<String, Value>,
) -> Result<String, String> {
    let store = ProviderCredentialStore::new().map_err(|error| {
        burin_tui_util::localized_format!("Could not open credential store: {error}", error = error)
    })?;
    let action = args.first().map(String::as_str).unwrap_or("list");
    match action {
        "list" | "status" | "" => {
            let accounts = store.list().map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not list credentials: {error}",
                    error = error
                )
            })?;
            // Same renderer as `burin headless keys list`: a file fallback is
            // named on both surfaces or on neither.
            Ok(render_credential_listing(
                store.backend(),
                store.fallback_reason(),
                &accounts,
            ))
        }
        "set" | "add" => {
            let provider = args
                .get(1)
                .filter(|provider| !provider.is_empty())
                .ok_or_else(keys_usage)?;
            let value = extra
                .get("value")
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty())
                .ok_or_else(keys_usage)?;
            store.set(provider, value).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not store credential for {provider}: {error}",
                    error = error,
                    provider = provider
                )
            })?;
            Ok(burin_tui_util::localized_format!(
                "Stored credential for {provider}",
                provider = provider
            ))
        }
        "get" => {
            let provider = args
                .get(1)
                .filter(|provider| !provider.is_empty())
                .ok_or_else(|| {
                    burin_tui_util::localization::translate("Usage: /keys get <provider>")
                        .to_string()
                })?;
            let Some(value) = store.get(provider).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not read credential for {provider}: {error}",
                    error = error,
                    provider = provider
                )
            })?
            else {
                return Err(burin_tui_util::localized_format!(
                    "No credential stored for {provider}.",
                    provider = provider
                ));
            };
            let bytes = copy_secret_to_clipboard(&value).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not copy credential for {provider}: {error}",
                    error = error,
                    provider = provider
                )
            })?;
            Ok(burin_tui_util::localized_format!(
                "Copied credential for {provider} to clipboard ({}).",
                format_bytes(bytes as u64),
                provider = provider
            ))
        }
        "delete" | "clear" | "remove" => {
            let provider = args
                .get(1)
                .filter(|provider| !provider.is_empty())
                .ok_or_else(keys_usage)?;
            store.delete(provider).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not delete credential for {provider}: {error}",
                    error = error,
                    provider = provider
                )
            })?;
            Ok(burin_tui_util::localized_format!(
                "Deleted credential for {provider}",
                provider = provider
            ))
        }
        _ => Err(keys_usage()),
    }
}

/// Dispatch credential and session input commands against the app-owned stores.
pub(super) fn run(
    context: &mut AppCommandContext<'_>,
    action: &str,
    args: &[String],
) -> CommandResult {
    match action {
        "/secrets" | "/variables" => {
            super::session_inputs::run(context.app, context.transport, action, args).map(Some)
        }
        "/keys" => {
            if let Some(provider) = hidden_key_entry_provider(args)? {
                context.app.begin_credential_entry(provider.clone());
                return Ok(Some(burin_tui_util::localized_format!("Enter credential for {provider} in the composer; input is hidden. Press Enter to store or Esc to cancel.", provider = provider)));
            }
            let (store_args, extra) = interactive_keys_store_args(args)?;
            Ok(Some(run_interactive_keys(&store_args, &extra)?))
        }
        _ => context.not_wired(action, ""),
    }
}
