//! Native provider credential management for `burin headless keys`.

use anyhow::{anyhow, Result};
use burin_tui_host::{render_credential_listing, ProviderCredentialStore};
use serde_json::{json, Value};

use crate::cli::PassthroughArgs;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OutputFormat {
    Text,
    Json,
}

#[derive(Debug)]
struct KeysArgs {
    tokens: Vec<String>,
    output_format: OutputFormat,
}

#[derive(Debug)]
struct KeysResult {
    ok: bool,
    text: String,
    payload: Value,
}

pub fn run_keys(_project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let parsed = parse_keys_args(&args.args)?;
    let result = dispatch_keys(&parsed.tokens)?;
    if parsed.output_format == OutputFormat::Json {
        let mut payload = result.payload;
        if let Value::Object(ref mut object) = payload {
            object.insert("ok".to_string(), Value::Bool(result.ok));
        }
        return Ok(payload);
    }
    Ok(json!({
        "ok": result.ok,
        "text": result.text,
        "payload": result.payload,
    }))
}

fn parse_keys_args(args: &[String]) -> Result<KeysArgs> {
    let mut tokens = Vec::new();
    let mut output_format = OutputFormat::Text;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        match arg.as_str() {
            "--json" | "--jsonl" | "--output=json" | "--output=jsonl" => {
                output_format = OutputFormat::Json;
            }
            "--output" => {
                index += 1;
                let Some(next) = args.get(index) else {
                    return Err(anyhow!(
                        "[usage] keys --output requires text, json, or jsonl."
                    ));
                };
                match next.as_str() {
                    "json" | "jsonl" => output_format = OutputFormat::Json,
                    "text" => output_format = OutputFormat::Text,
                    other => {
                        return Err(anyhow!(
                            "[usage] keys --output does not support \"{other}\"."
                        ))
                    }
                }
            }
            other => tokens.push(other.to_string()),
        }
        index += 1;
    }
    Ok(KeysArgs {
        tokens,
        output_format,
    })
}

fn dispatch_keys(args: &[String]) -> Result<KeysResult> {
    let action = args
        .first()
        .map(|arg| arg.to_ascii_lowercase())
        .unwrap_or_else(|| "list".to_string());
    let store = ProviderCredentialStore::new()
        .map_err(|error| anyhow!("could not open credential store: {error}"))?;
    match action.as_str() {
        "" | "list" | "status" => list_keys(&store),
        "get" => {
            let Some(provider) = args.get(1).filter(|provider| !provider.is_empty()) else {
                return Ok(usage_result(
                    "get",
                    "Usage: burin headless keys get <provider>",
                    "missing_provider",
                ));
            };
            get_key(&store, provider)
        }
        "set" | "add" => {
            let Some(provider) = args.get(1).filter(|provider| !provider.is_empty()) else {
                return Ok(usage_result(
                    "set",
                    "Usage: burin headless keys set <provider> --from-env <ENV_VAR>",
                    "missing_argument",
                ));
            };
            let Some(value) = key_value_from_env(args) else {
                return Ok(usage_result(
                    "set",
                    "Usage: burin headless keys set <provider> --from-env <ENV_VAR>",
                    "missing_argument",
                ));
            };
            set_key(&store, provider, &value)
        }
        "delete" | "clear" | "remove" => {
            let Some(provider) = args.get(1).filter(|provider| !provider.is_empty()) else {
                return Ok(usage_result(
                    "delete",
                    "Usage: burin headless keys delete <provider>",
                    "missing_provider",
                ));
            };
            delete_key(&store, provider)
        }
        _ => Ok(KeysResult {
            ok: false,
            text: format!(
                "Unknown keys action: {action}\n\
                 Usage: burin headless keys {{list|get|set|delete}} [provider] [--from-env ENV_VAR]"
            ),
            payload: json!({ "action": action, "error": "unknown_action" }),
        }),
    }
}

fn key_value_from_env(args: &[String]) -> Option<String> {
    if args.len() != 4 || args.get(2).map(String::as_str) != Some("--from-env") {
        return None;
    }
    let env_name = args.get(3)?;
    if !env_var_name_is_safe(env_name) {
        return None;
    }
    std::env::var(env_name)
        .ok()
        .filter(|value| !value.trim().is_empty())
}

fn env_var_name_is_safe(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first == '_' || first.is_ascii_alphabetic())
        && chars.all(|ch| ch == '_' || ch.is_ascii_alphanumeric())
}

fn list_keys(store: &ProviderCredentialStore) -> Result<KeysResult> {
    let accounts = store
        .list()
        .map_err(|error| anyhow!("could not list credentials: {error}"))?;
    let backend = store.backend();
    let fallback_reason = store.fallback_reason();
    let text = render_credential_listing(backend, fallback_reason, &accounts);
    let entries = accounts
        .iter()
        .map(|account| json!({ "account": account, "configured": true }))
        .collect::<Vec<_>>();
    Ok(KeysResult {
        ok: true,
        text,
        payload: json!({
            "action": "list",
            "accounts": entries,
            "count": accounts.len(),
            // Where the secrets actually live. Typed so a file fallback on a
            // headless Linux box is a fact a user (or a support transcript)
            // can read, not a silent degrade.
            "backend": backend.id(),
            "backend_description": backend.description(),
            "os_protected": backend.is_os_protected(),
            "encrypted_at_rest": backend.is_encrypted_at_rest(),
            "fallback_reason": fallback_reason,
        }),
    })
}

fn get_key(store: &ProviderCredentialStore, provider: &str) -> Result<KeysResult> {
    match store
        .get(provider)
        .map_err(|error| anyhow!("could not read credential for {provider}: {error}"))?
    {
        Some(value) => Ok(KeysResult {
            ok: true,
            text: value.clone(),
            payload: json!({
                "action": "get",
                "account": provider,
                "configured": true,
                "value": value,
            }),
        }),
        None => Ok(KeysResult {
            ok: false,
            text: format!("No credential stored for '{provider}'"),
            payload: json!({
                "action": "get",
                "account": provider,
                "configured": false,
            }),
        }),
    }
}

fn set_key(store: &ProviderCredentialStore, provider: &str, value: &str) -> Result<KeysResult> {
    store
        .set(provider, value)
        .map_err(|error| anyhow!("could not store credential for {provider}: {error}"))?;
    Ok(KeysResult {
        ok: true,
        text: format!("Stored credential for {provider}"),
        payload: json!({
            "action": "set",
            "account": provider,
            "stored": true,
        }),
    })
}

fn delete_key(store: &ProviderCredentialStore, provider: &str) -> Result<KeysResult> {
    store
        .delete(provider)
        .map_err(|error| anyhow!("could not delete credential for {provider}: {error}"))?;
    Ok(KeysResult {
        ok: true,
        text: format!("Deleted credential for {provider}"),
        payload: json!({
            "action": "delete",
            "account": provider,
            "deleted": true,
        }),
    })
}

fn usage_result(action: &str, text: &str, error: &str) -> KeysResult {
    KeysResult {
        ok: false,
        text: text.to_string(),
        payload: json!({ "action": action, "error": error }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_host::CredentialBackend;

    #[test]
    fn output_flags_are_removed_before_action_parsing() {
        let parsed = parse_keys_args(&[
            "--output".to_string(),
            "json".to_string(),
            "list".to_string(),
        ])
        .unwrap();
        assert_eq!(parsed.output_format, OutputFormat::Json);
        assert_eq!(parsed.tokens, vec!["list".to_string()]);
    }

    /// A file fallback must be printed, with its reason, so a user on a
    /// headless Linux box is told their keys are not in a keyring.
    #[test]
    fn the_listing_names_the_active_storage_backend() {
        let keyring = render_credential_listing(CredentialBackend::SystemKeyring, None, &[]);
        assert_eq!(
            keyring,
            format!(
                "Storage: {}\nNo credentials stored.",
                CredentialBackend::SystemKeyring.description()
            )
        );

        let fallback = render_credential_listing(
            CredentialBackend::File,
            Some("no system keyring available: dbus session bus not found"),
            &["openai".to_string()],
        );
        assert!(fallback.contains("no keyring available"));
        assert!(fallback.contains("Reason: no system keyring available"));
        assert!(fallback.contains("  openai: set"));
    }

    /// The JSON answer carries the at-rest fact separately from OS protection,
    /// so a sealed file reads as encrypted without claiming the OS holds it.
    #[test]
    fn the_json_listing_distinguishes_sealed_from_plain_files() {
        let store = ProviderCredentialStore::encrypted_file(
            tempfile::TempDir::new()
                .unwrap()
                .path()
                .join("credentials.enc.json"),
            burin_tui_host::FileKey::new("k").unwrap(),
        );
        let result = list_keys(&store).unwrap();
        assert_eq!(result.payload["backend"], "encrypted-file");
        assert_eq!(result.payload["encrypted_at_rest"], true);
        assert_eq!(result.payload["os_protected"], false);

        let plain = list_keys(&ProviderCredentialStore::file(
            tempfile::TempDir::new()
                .unwrap()
                .path()
                .join("credentials.json"),
        ))
        .unwrap();
        assert_eq!(plain.payload["backend"], "file");
        assert_eq!(plain.payload["encrypted_at_rest"], false);
    }

    #[test]
    fn set_requires_from_env_value() {
        assert!(key_value_from_env(&[
            "set".to_string(),
            "openai".to_string(),
            "sk-in-argv".to_string(),
        ])
        .is_none());
    }

    #[test]
    fn set_reads_value_from_safe_env_name() {
        std::env::set_var("BURIN_HEADLESS_KEYS_TEST_SECRET", "sk-from-env");
        assert_eq!(
            key_value_from_env(&[
                "set".to_string(),
                "openai".to_string(),
                "--from-env".to_string(),
                "BURIN_HEADLESS_KEYS_TEST_SECRET".to_string(),
            ]),
            Some("sk-from-env".to_string())
        );
        std::env::remove_var("BURIN_HEADLESS_KEYS_TEST_SECRET");
    }
}
