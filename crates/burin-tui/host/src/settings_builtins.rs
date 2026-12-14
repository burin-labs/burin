//! `settings.*` builtins: the agent's read and write access to the user's
//! settings file. Validation and the write itself belong to
//! `burin_tui_util::user_settings`; this only resolves the file and maps
//! refusals onto typed host errors.

use std::path::PathBuf;

use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
use burin_tui_util::{agent_config, user_settings};
use serde_json::Value;

use super::BurinHostResponder;

impl BurinHostResponder {
    pub(super) fn dispatch_settings(&self, op: &str, args: &Value) -> HostResponse {
        let Some(path) = self.user_config_path() else {
            return settings_error(
                "No settings file: neither BURIN_HOME nor a home folder is set.",
            );
        };
        let result = match op {
            "list" => user_settings::list(&path),
            "set" => {
                let Some(key) = args.get("key").and_then(Value::as_str) else {
                    return settings_error("settings.set requires { key, value }");
                };
                let Some(value) = args.get("value") else {
                    return settings_error("settings.set requires { key, value }");
                };
                user_settings::set(&path, key, value)
            }
            _ => return settings_error(format!("settings: unsupported op '{op}'")),
        };
        match result {
            Ok(value) => HostResponse::Ok(value),
            Err(error) => settings_error(error.to_string()),
        }
    }

    fn user_config_path(&self) -> Option<PathBuf> {
        self.config
            .user_config_path
            .clone()
            .or_else(agent_config::config_path)
    }
}

fn settings_error(message: impl Into<String>) -> HostResponse {
    HostResponse::Err {
        code: JSONRPC_INVALID_PARAMS,
        message: message.into(),
    }
}
