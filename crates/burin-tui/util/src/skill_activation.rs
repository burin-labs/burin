//! Shared skill-activation explain helper for TUI/headless surfaces.
//!
//! The activation decision and user-facing explanation live in Harn
//! (`workspace/skills.harn` + `lib/context/skill-activation.harn`). This module
//! only passes the already resolved SKILL.md catalog into that diagnostic and
//! unwraps the transport payload returned by the Harn runner.

use anyhow::Result;
use serde_json::{json, Map, Value};

use crate::{harn_driver, skill_activation_dogfood, skill_catalog};

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct SkillDogfoodOptions {
    pub headless_probe: bool,
    pub live_headless: bool,
    pub headless_binary: Option<String>,
    pub fixture: Option<String>,
    pub skill_name: Option<String>,
    pub model: Option<String>,
    pub timeout_seconds: Option<u64>,
    pub repeat: Option<u64>,
}

impl SkillDogfoodOptions {
    fn pipeline_input(&self) -> Map<String, Value> {
        let mut extra = Map::new();
        extra.insert(
            "headless_probe".to_string(),
            Value::Bool(self.headless_probe),
        );
        extra.insert("live_headless".to_string(), Value::Bool(self.live_headless));
        insert_optional_string(
            &mut extra,
            "headless_binary",
            self.headless_binary.as_deref(),
        );
        insert_optional_string(&mut extra, "fixture", self.fixture.as_deref());
        insert_optional_string(&mut extra, "skill_name", self.skill_name.as_deref());
        insert_optional_string(&mut extra, "model", self.model.as_deref());
        if let Some(timeout_seconds) = self.timeout_seconds {
            extra.insert("timeout_seconds".to_string(), json!(timeout_seconds));
        }
        if let Some(repeat) = self.repeat {
            extra.insert("repeat".to_string(), json!(repeat));
        }
        extra
    }
}

pub fn explain(
    project_root: &str,
    project_skills_enabled: bool,
    task_text: Option<&str>,
) -> Result<String> {
    let payload = explain_payload(project_root, project_skills_enabled, task_text, None)?;
    Ok(render_text_payload(&payload, "Skill activation explain"))
}

pub fn explain_report(
    project_root: &str,
    project_skills_enabled: bool,
    task_text: Option<&str>,
) -> Result<Value> {
    explain_payload(
        project_root,
        project_skills_enabled,
        task_text,
        Some("json"),
    )
}

fn explain_payload(
    project_root: &str,
    project_skills_enabled: bool,
    task_text: Option<&str>,
    output_format: Option<&str>,
) -> Result<Value> {
    let catalog = skill_catalog::skill_catalog_metadata(project_root);
    let included_entries = if project_skills_enabled {
        catalog
            .entries
            .iter()
            .map(skill_entry_metadata_value)
            .collect::<Vec<_>>()
    } else {
        Vec::new()
    };
    let mut extra = Map::new();
    extra.insert("skills".to_string(), Value::Array(included_entries));
    extra.insert(
        "skills_enabled".to_string(),
        Value::Bool(project_skills_enabled),
    );
    extra.insert(
        "local_skill_catalog_total".to_string(),
        json!(catalog.total),
    );
    if let Some(output_format) = output_format {
        extra.insert(
            "output_format".to_string(),
            Value::String(output_format.to_string()),
        );
    }
    if let Some(task_text) = task_text.map(str::trim).filter(|value| !value.is_empty()) {
        extra.insert(
            "task_text".to_string(),
            Value::String(task_text.to_string()),
        );
    }
    harn_driver::run_pipeline(
        project_root,
        "skills",
        &["explain".to_string()],
        false,
        &extra,
    )
}

pub fn dogfood(project_root: &str, options: &SkillDogfoodOptions) -> Result<String> {
    let payload = harn_driver::run_pipeline(
        project_root,
        "skills",
        &["dogfood".to_string()],
        true,
        &options.pipeline_input(),
    )?;
    Ok(skill_activation_dogfood::render_dogfood(&payload))
}

fn insert_optional_string(extra: &mut Map<String, Value>, key: &str, value: Option<&str>) {
    if let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) {
        extra.insert(key.to_string(), Value::String(value.to_string()));
    }
}

fn skill_entry_metadata_value(entry: &skill_catalog::SkillCatalogEntry) -> Value {
    let mut object = Map::new();
    object.insert("id".to_string(), Value::String(entry.id.clone()));
    object.insert("name".to_string(), Value::String(entry.name.clone()));
    object.insert("source".to_string(), Value::String(entry.source.clone()));
    object.insert(
        "skill_file".to_string(),
        Value::String(entry.skill_file.to_string_lossy().into_owned()),
    );
    if let Some(skill_dir) = entry.skill_file.parent() {
        object.insert(
            "skill_dir".to_string(),
            Value::String(skill_dir.to_string_lossy().into_owned()),
        );
    }
    object.insert(
        "description".to_string(),
        Value::String(entry.description.clone()),
    );
    if let Some(license) = &entry.license {
        object.insert("license".to_string(), Value::String(license.clone()));
    }
    if !entry.compatibility.is_empty() {
        object.insert(
            "compatibility".to_string(),
            Value::Array(
                entry
                    .compatibility
                    .iter()
                    .cloned()
                    .map(Value::String)
                    .collect(),
            ),
        );
    }
    if !entry.metadata.is_empty() {
        object.insert(
            "metadata".to_string(),
            Value::Object(entry.metadata.clone()),
        );
    }
    object.insert(
        "user_invocable".to_string(),
        Value::Bool(entry.user_invocable),
    );
    object.insert(
        "disable_model_invocation".to_string(),
        Value::Bool(entry.disable_model_invocation),
    );
    object.insert(
        "allowed_tools".to_string(),
        Value::Array(
            entry
                .allowed_tools
                .iter()
                .cloned()
                .map(Value::String)
                .collect(),
        ),
    );
    if !entry.paths.is_empty() {
        object.insert(
            "paths".to_string(),
            Value::Array(entry.paths.iter().cloned().map(Value::String).collect()),
        );
    }
    if !entry.mcp.is_empty() {
        object.insert(
            "mcp".to_string(),
            Value::Array(entry.mcp.iter().cloned().map(Value::String).collect()),
        );
    }
    if !entry.requires_mcp.is_empty() {
        object.insert(
            "requires_mcp".to_string(),
            Value::Array(
                entry
                    .requires_mcp
                    .iter()
                    .cloned()
                    .map(Value::String)
                    .collect(),
            ),
        );
    }
    if let Some(when_to_use) = &entry.when_to_use {
        object.insert(
            "when_to_use".to_string(),
            Value::String(when_to_use.clone()),
        );
    }
    Value::Object(object)
}

fn render_text_payload(payload: &Value, operation: &str) -> String {
    if let Some(error) = payload.get("error").and_then(Value::as_str) {
        return format!("{operation} failed: {error}");
    }
    for key in ["stdout", "data"] {
        if let Some(text) = payload.get(key).and_then(Value::as_str) {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    if let Some(text) = payload.as_str() {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    format!("{operation} returned no output.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn render_text_payload_unwraps_harn_stdout() {
        assert_eq!(
            render_text_payload(
                &json!({
                    "exit_code": 0,
                    "stdout": "Skill activation\nRendered\n- `git`\n",
                    "stderr": "",
                }),
                "Skill activation explain",
            ),
            "Skill activation\nRendered\n- `git`"
        );
    }

    #[test]
    fn render_text_payload_reports_transport_error() {
        assert_eq!(
            render_text_payload(
                &json!({
                    "error": "invalid JSON envelope",
                    "exit_code": 1,
                }),
                "Skill activation explain",
            ),
            "Skill activation explain failed: invalid JSON envelope"
        );
    }

    #[test]
    fn explain_catalog_entry_omits_skill_body() {
        let entry = skill_catalog::SkillCatalogEntry {
            id: "burin-project:heavy".to_string(),
            name: "heavy".to_string(),
            source: "burin-project".to_string(),
            skill_file: std::path::PathBuf::from("/repo/.burin/skills/heavy/SKILL.md"),
            summary: "Heavy project skill".to_string(),
            description: "Use for heavy workflows.".to_string(),
            body: "A".repeat(100_000),
            license: None,
            compatibility: Vec::new(),
            metadata: Map::new(),
            when_to_use: Some("Task mentions heavy workflow.".to_string()),
            allowed_tools: vec!["read".to_string()],
            paths: vec!["heavy/**".to_string()],
            mcp: Vec::new(),
            requires_mcp: Vec::new(),
            user_invocable: true,
            disable_model_invocation: false,
            frontmatter: Map::new(),
        };

        let value = skill_entry_metadata_value(&entry);

        assert!(value.get("body").is_none());
        assert_eq!(
            value.get("description").and_then(Value::as_str),
            Some("Use for heavy workflows.")
        );
        assert_eq!(
            value
                .get("paths")
                .and_then(Value::as_array)
                .and_then(|values| values.first())
                .and_then(Value::as_str),
            Some("heavy/**")
        );
    }
}
