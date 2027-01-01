//! Effective MCP runtime projection.
//!
//! This module is the one read-side seam between layered `mcp.json` documents
//! and the Harn-facing server specifications. It deliberately accepts a
//! missing user home: a project-owned MCP bundle must remain discoverable by a
//! hermetic headless reader.

use std::collections::BTreeMap;
use std::path::Path;

use serde_json::{json, Map, Value};

use super::filesystem_arguments::normalized_filesystem_arguments;
use super::{
    load_json_if_exists, readable_project_mcp_config_path, string_field_any, user_mcp_config_path,
    McpHttpAuthorizationConfig,
};

/// Reads the user layer when it is available, then applies the project layer.
/// The project layer is always present in the search path so `env -i` execution
/// remains able to discover a promoted repository capability.
fn readable_mcp_config_paths(project_root: &str) -> Vec<std::path::PathBuf> {
    let mut paths = Vec::with_capacity(2);
    if let Ok(user_path) = user_mcp_config_path() {
        paths.push(user_path);
    }
    paths.extend(readable_project_mcp_config_path(project_root));
    paths
}

fn merged_server_documents(project_root: &str) -> Result<BTreeMap<String, Value>, String> {
    let mut merged = BTreeMap::new();
    for path in readable_mcp_config_paths(project_root) {
        let Some(doc) = load_json_if_exists(&path)? else {
            continue;
        };
        let Some(server_map) = doc.get("mcpServers").and_then(Value::as_object) else {
            continue;
        };
        for (name, raw) in server_map {
            if raw.as_object().is_some() {
                merged.insert(name.clone(), raw.clone());
            }
        }
    }
    Ok(merged)
}

pub fn configured_http_authorization(
    project_root: &str,
    name: &str,
) -> Result<Option<McpHttpAuthorizationConfig>, String> {
    Ok(merged_server_documents(project_root)?
        .get(name)
        .and_then(|raw| http_authorization_config(name, raw)))
}

pub fn runtime_server_configs(project_root: &str) -> Result<Vec<Value>, String> {
    Ok(merged_server_documents(project_root)?
        .into_iter()
        .filter_map(|(name, raw)| runtime_server_config(&name, &raw, project_root))
        .collect())
}

/// The program a configured tool server on this computer starts with.
pub struct LocalServerProgram {
    pub server: String,
    /// The program alone: arguments and environment values can hold keys.
    pub program: String,
    pub installed: bool,
}

/// Look for each program where Harn would start it, without starting it.
pub fn local_server_programs(project_root: &str) -> Result<Vec<LocalServerProgram>, String> {
    let servers = runtime_server_configs(project_root)?;
    Ok(servers
        .iter()
        .filter_map(|server| {
            let command = server["command"].as_str()?;
            let installed = if Path::new(command).components().count() > 1 {
                Path::new(project_root).join(command).is_file()
            } else {
                let value = |name: &str| server["env"][name].as_str().map(str::to_string);
                crate::local_ollama::find_on_path(&value, command).is_some()
            };
            // A whole command line in this field cannot start. Name its program only.
            let program = match command.split_once(char::is_whitespace) {
                Some((first, _)) => format!("{first} ..."),
                None => command.to_string(),
            };
            Some(LocalServerProgram {
                server: server["name"].as_str()?.to_string(),
                program,
                installed,
            })
        })
        .collect())
}

fn runtime_server_config(name: &str, raw: &Value, project_root: &str) -> Option<Value> {
    let object = raw.as_object()?;
    let transport = runtime_transport(object);
    let mut spec = Map::new();
    spec.insert("name".to_string(), json!(name));
    spec.insert("lazy".to_string(), json!(true));
    if object
        .get("eagerSchemas")
        .or_else(|| object.get("eager_schemas"))
        .and_then(Value::as_bool)
        == Some(true)
    {
        spec.insert("eager_schemas".to_string(), json!(true));
    }
    // `protocolMode` / `protocol_mode` remain accepted in user mcp.json for
    // compatibility, but Harn removed the client option in v0.10.53+. Intentionally
    // omit the key from the runtime spec rather than forwarding a no-op.
    append_optional_string(
        &mut spec,
        "protocol_version",
        string_field_any(object, &["protocolVersion", "protocol_version"]),
    );
    append_optional_string(
        &mut spec,
        "proxy_server_name",
        string_field_any(object, &["proxyServerName", "proxy_server_name"]),
    );
    append_optional_string(
        &mut spec,
        "auth_token",
        string_field_any(object, &["authToken", "auth_token"]),
    );

    if transport.contains("http") {
        let url = string_field_any(object, &["url"])?;
        spec.insert("transport".to_string(), json!("http"));
        spec.insert("url".to_string(), json!(url));
        return Some(Value::Object(spec));
    }

    let command = string_field_any(object, &["command"])?;
    let harn = (command == "harn")
        .then(|| crate::harn_driver::find_harn_binary(project_root))
        .flatten();
    let command = harn
        .as_ref()
        .map(|binary| binary.path().to_string_lossy().into_owned())
        .unwrap_or(command);
    let args = object
        .get("args")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(ToString::to_string)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let args = normalized_filesystem_arguments(args, project_root);
    let mut env = object
        .get("env")
        .and_then(Value::as_object)
        .map(|env| {
            env.iter()
                .filter_map(|(key, value)| {
                    value
                        .as_str()
                        .map(|value| (key.clone(), Value::String(value.to_string())))
                })
                .collect::<Map<_, _>>()
        })
        .unwrap_or_default();
    if let Some((name, value)) = harn.as_ref().and_then(|binary| binary.launch_env()) {
        env.insert(name.to_string(), json!(value.to_string_lossy()));
    }
    spec.insert("transport".to_string(), json!("stdio"));
    spec.insert("command".to_string(), json!(command));
    spec.insert("args".to_string(), json!(args));
    spec.insert("env".to_string(), Value::Object(env));
    if Path::new(project_root).is_dir() {
        spec.insert("cwd".to_string(), json!(project_root));
    }
    Some(Value::Object(spec))
}

fn http_authorization_config(name: &str, raw: &Value) -> Option<McpHttpAuthorizationConfig> {
    let object = raw.as_object()?;
    if !runtime_transport(object).contains("http") {
        return None;
    }
    let url = string_field_any(object, &["url"])?;
    let auth = object.get("auth").and_then(Value::as_object);
    Some(McpHttpAuthorizationConfig {
        name: name.to_string(),
        url,
        client_id: string_field_any_nested(auth, object, &["client_id", "clientId", "client-id"]),
        client_secret_id: string_field_any_nested(
            auth,
            object,
            &[
                "client_secret_id",
                "clientSecretID",
                "client-secret-id",
                "client_secret_ref",
                "clientSecretRef",
            ],
        ),
        scopes: string_field_any_nested(auth, object, &["scopes", "scope"]),
    })
}

fn runtime_transport(object: &Map<String, Value>) -> String {
    string_field_any(object, &["transport"])
        .or_else(|| string_field_any(object, &["url"]).map(|_| "http".to_string()))
        .unwrap_or_else(|| "stdio".to_string())
        .trim()
        .to_ascii_lowercase()
}

fn string_field_any_nested(
    nested: Option<&Map<String, Value>>,
    fallback: &Map<String, Value>,
    keys: &[&str],
) -> Option<String> {
    nested
        .and_then(|object| string_field_any(object, keys))
        .or_else(|| string_field_any(fallback, keys))
}

fn append_optional_string(target: &mut Map<String, Value>, key: &str, value: Option<String>) {
    if let Some(value) = value {
        target.insert(key.to_string(), Value::String(value));
    }
}
