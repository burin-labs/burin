//! OpenCode `opencode.json{,c}` command ingestion.
//!
//! The public custom-command loader owns precedence and built-in collision
//! handling; this module only turns one config file into normalized command
//! objects.

use std::path::Path;

use crate::custom::{
    is_valid_command_word, CustomCommandScope, CustomCommandSource, CustomSlashCommand,
};
use crate::frontmatter::parse_tool_list;
use serde_json::Value;

pub(crate) fn commands_from_config(
    path: &Path,
    scope: CustomCommandScope,
) -> Vec<CustomSlashCommand> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    let Some(config) = parse_json_or_jsonc(&text) else {
        return Vec::new();
    };
    let Some(commands) = config.get("command").and_then(Value::as_object) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    let mut names = commands.keys().cloned().collect::<Vec<_>>();
    names.sort();
    for stem in names {
        let Some(command) = command_from_value(path, scope, &stem, commands.get(&stem)) else {
            continue;
        };
        out.push(command);
    }
    out
}

fn command_from_value(
    path: &Path,
    scope: CustomCommandScope,
    stem: &str,
    value: Option<&Value>,
) -> Option<CustomSlashCommand> {
    if !is_valid_command_word(stem) {
        return None;
    }
    let entry = value?.as_object()?;
    let template = value_string(entry.get("template")).filter(|value| !value.is_empty())?;
    let source = format!("{}#command.{stem}", path.to_string_lossy());
    let summary = value_string(entry.get("description"))
        .filter(|description| !description.is_empty())
        .or_else(|| {
            template
                .lines()
                .map(str::trim)
                .find(|line| !line.is_empty())
                .map(str::to_string)
        })
        .unwrap_or_else(|| {
            burin_tui_util::localized_format!("Custom command from {source}", source = source)
        });

    Some(CustomSlashCommand {
        name: format!("/{stem}"),
        summary,
        argument_hint: value_string(
            entry
                .get("argument-hint")
                .or_else(|| entry.get("argument_hint")),
        )
        .filter(|value| !value.is_empty()),
        template,
        scope,
        path: source,
        source: CustomCommandSource::OpenCodeConfig,
        allowed_tools: value_string_list(
            entry
                .get("allowed-tools")
                .or_else(|| entry.get("allowed_tools")),
        ),
        model: value_string(entry.get("model")).filter(|value| !value.is_empty()),
        agent: value_string(entry.get("agent")).filter(|value| !value.is_empty()),
        subtask: entry.get("subtask").and_then(value_bool),
        disable_model_invocation: entry
            .get("disable-model-invocation")
            .or_else(|| entry.get("disable_model_invocation"))
            .and_then(value_bool)
            .unwrap_or(false),
    })
}

fn parse_json_or_jsonc(text: &str) -> Option<Value> {
    jsonc_parser::parse_to_serde_value(text, &Default::default()).ok()
}

fn value_string(value: Option<&Value>) -> Option<String> {
    match value? {
        Value::String(value) => Some(value.trim().to_string()),
        _ => None,
    }
}

fn value_bool(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(value) => Some(*value),
        Value::String(value) => match value.trim().to_ascii_lowercase().as_str() {
            "true" | "yes" | "on" => Some(true),
            "false" | "no" | "off" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

fn value_string_list(value: Option<&Value>) -> Vec<String> {
    match value {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| value_string(Some(item)))
            .filter(|item| !item.is_empty())
            .collect(),
        Some(Value::String(value)) => parse_tool_list(value.clone()),
        _ => Vec::new(),
    }
}
