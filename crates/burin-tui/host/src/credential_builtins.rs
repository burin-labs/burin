//! `credentials.*` builtins over the process provider-credential store.
//!
//! Split out of `lib.rs` (#6591). The precedence order itself lives in
//! `provider_env::resolve_credential`, shared with model preflight.

use burin_tui_protocol::HostResponse;
use burin_tui_util::provider_env;
use serde_json::{json, Value};

use super::{BurinHostResponder, ProviderCredentialStore};

impl BurinHostResponder {
    pub(super) fn dispatch_credentials(&self, op: &str, args: &Value) -> HostResponse {
        let store = match self.config.credential_store_path.as_deref() {
            Some(path) => ProviderCredentialStore::resolve(Some(path)),
            None => ProviderCredentialStore::new(),
        };
        let store = match store {
            Ok(store) => store,
            Err(error) => return credential_error(format!("credentials.{op} failed: {error}")),
        };

        match op {
            "list" => match store.list() {
                Ok(accounts) => HostResponse::Ok(json!(accounts)),
                Err(error) => credential_error(format!("credentials.list failed: {error}")),
            },
            "get" => {
                let Some(account) = credential_account(args) else {
                    return credential_error("credentials.get requires { account }");
                };
                let environment_names = match credential_environment_names(args) {
                    Ok(names) => names,
                    Err(error) => return credential_error(error),
                };
                // The precedence order lives in `provider_env::resolve_credential`,
                // which model preflight also uses. Keeping both on one owner is
                // what stops this op and preflight from disagreeing about
                // whether the same credential exists (bc#6303).
                match provider_env::resolve_credential(
                    &self.project_root.to_string_lossy(),
                    &account,
                    &environment_names,
                    Some(&store),
                ) {
                    Ok(Some((provider_env::CredentialSource::DurableStore, value))) => {
                        HostResponse::Ok(json!({ "account": account, "value": value }))
                    }
                    Ok(Some((source, value))) => HostResponse::Ok(json!({
                        "account": account,
                        "source": source.label(),
                        "value": value,
                    })),
                    Ok(None) => HostResponse::Ok(json!({ "account": account, "value": null })),
                    Err(error) => credential_error(format!("credentials.get failed: {error}")),
                }
            }
            "set" => {
                let Some(account) = credential_account(args) else {
                    return credential_error("credentials.set requires { account, value }");
                };
                let Some(value) = args.get("value").and_then(Value::as_str) else {
                    return credential_error("credentials.set requires a string value");
                };
                match store.set(&account, value) {
                    Ok(()) => HostResponse::Ok(json!({ "account": account, "stored": true })),
                    Err(error) => credential_error(format!("credentials.set failed: {error}")),
                }
            }
            "delete" => {
                let Some(account) = credential_account(args) else {
                    return credential_error("credentials.delete requires { account }");
                };
                match store.delete(&account) {
                    Ok(()) => HostResponse::Ok(json!({ "account": account, "deleted": true })),
                    Err(error) => credential_error(format!("credentials.delete failed: {error}")),
                }
            }
            _ => credential_error(format!("credentials: unsupported op '{op}'")),
        }
    }
}

fn credential_account(args: &Value) -> Option<String> {
    args.get("account")
        .and_then(Value::as_str)
        .filter(|account| !account.is_empty())
        .map(ToString::to_string)
}

fn credential_environment_names(args: &Value) -> Result<Vec<String>, String> {
    let Some(raw) = args.get("environment_names") else {
        return Ok(Vec::new());
    };
    let Some(names) = raw.as_array() else {
        return Err("credentials.get environment_names must be a list".to_string());
    };
    if names.len() > 8 {
        return Err("credentials.get accepts at most 8 environment names".to_string());
    }
    names
        .iter()
        .map(|value| {
            let name = value.as_str().ok_or_else(|| {
                "credentials.get environment_names must contain strings".to_string()
            })?;
            let valid = !name.is_empty()
                && name.len() <= 128
                && name
                    .bytes()
                    .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_');
            valid.then(|| name.to_string()).ok_or_else(|| {
                "credentials.get environment names must use uppercase letters, digits, and underscores"
                    .to_string()
            })
        })
        .collect()
}

fn credential_error(message: impl Into<String>) -> HostResponse {
    HostResponse::Ok(json!({ "error": message.into() }))
}
