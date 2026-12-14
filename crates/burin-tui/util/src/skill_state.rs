//! Shared skill-state snapshots for TUI/headless/portal surfaces.
//!
//! Harn owns skill matching and activation. This module only normalizes the
//! structured activation report plus runtime lifecycle receipts into a compact
//! display/persistence shape.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{json, Map, Value};

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct SkillStateSnapshot {
    pub name: String,
    pub eligible: bool,
    pub shown: bool,
    pub omitted: bool,
    pub loaded: bool,
    pub reason: Option<String>,
    pub omission_reason: Option<String>,
    pub allowed_tools: Vec<String>,
    pub iteration: Option<u64>,
}

impl SkillStateSnapshot {
    pub fn state(&self) -> &'static str {
        if self.loaded {
            "loaded"
        } else if self.shown {
            "shown"
        } else if self.omitted {
            "omitted"
        } else {
            "eligible"
        }
    }

    pub fn to_snake_value(&self) -> Value {
        let mut value = Map::new();
        value.insert("name".to_string(), json!(self.name));
        value.insert("state".to_string(), json!(self.state()));
        value.insert("eligible".to_string(), json!(self.eligible));
        value.insert("shown".to_string(), json!(self.shown));
        value.insert("omitted".to_string(), json!(self.omitted));
        value.insert("loaded".to_string(), json!(self.loaded));
        if let Some(reason) = &self.reason {
            value.insert("reason".to_string(), json!(reason));
        }
        if let Some(reason) = &self.omission_reason {
            value.insert("omission_reason".to_string(), json!(reason));
        }
        if !self.allowed_tools.is_empty() {
            value.insert("allowed_tools".to_string(), json!(self.allowed_tools));
        }
        if let Some(iteration) = self.iteration {
            value.insert("iteration".to_string(), json!(iteration));
        }
        Value::Object(value)
    }

    pub fn to_camel_value(&self) -> Value {
        let mut value = Map::new();
        value.insert("name".to_string(), json!(self.name));
        value.insert("state".to_string(), json!(self.state()));
        value.insert("eligible".to_string(), json!(self.eligible));
        value.insert("shown".to_string(), json!(self.shown));
        value.insert("omitted".to_string(), json!(self.omitted));
        value.insert("loaded".to_string(), json!(self.loaded));
        if let Some(reason) = &self.reason {
            value.insert("reason".to_string(), json!(reason));
        }
        if let Some(reason) = &self.omission_reason {
            value.insert("omissionReason".to_string(), json!(reason));
        }
        if !self.allowed_tools.is_empty() {
            value.insert("allowedTools".to_string(), json!(self.allowed_tools));
        }
        if let Some(iteration) = self.iteration {
            value.insert("iteration".to_string(), json!(iteration));
        }
        Value::Object(value)
    }
}

pub fn snapshots_from_activation_report(report: &Value) -> Vec<SkillStateSnapshot> {
    let rendered = string_set(report, "rendered_names");
    let omitted = string_set(report, "omitted_names");
    let detected = string_set(report, "detected_names");
    let external = string_set(report, "external_names");
    let suppressed = string_set(report, "suppressed_external_names");
    let missing = string_set(report, "missing_registry_names");
    let card_reasons = string_map(report, "card_reasons");
    let activation_reasons = string_map(report, "activation_reasons");
    let suppressed_reasons = string_map(report, "suppressed_card_reasons");

    let mut names = BTreeSet::new();
    for set in [
        &rendered,
        &omitted,
        &detected,
        &external,
        &suppressed,
        &missing,
    ] {
        for name in set {
            names.insert(name.clone());
        }
    }

    names
        .into_iter()
        .map(|name| {
            let shown = rendered.contains(&name);
            let omitted_by_budget = omitted.contains(&name);
            let suppressed_by_policy = suppressed.contains(&name);
            let missing_registry = missing.contains(&name);
            let reason = card_reasons
                .get(&name)
                .or_else(|| activation_reasons.get(&name))
                .cloned()
                .filter(|value| !value.trim().is_empty());
            let omission_reason = if let Some(reason) = suppressed_reasons.get(&name) {
                Some(reason.clone())
            } else if missing_registry {
                Some("missing registry entry".to_string())
            } else if omitted_by_budget {
                Some("over card budget".to_string())
            } else {
                None
            };
            SkillStateSnapshot {
                name,
                eligible: true,
                shown,
                omitted: omitted_by_budget || suppressed_by_policy || missing_registry,
                loaded: false,
                reason,
                omission_reason,
                allowed_tools: Vec::new(),
                iteration: None,
            }
        })
        .collect()
}

pub fn snapshots_from_skill_state_checkpoint(checkpoint: &Value) -> Vec<SkillStateSnapshot> {
    checkpoint
        .get("states")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(snapshot_from_value)
        .collect()
}

pub fn merge_skill_state(states: &mut Vec<SkillStateSnapshot>, next: SkillStateSnapshot) {
    let Some(existing) = states.iter_mut().find(|state| state.name == next.name) else {
        states.push(next);
        states.sort_by(|left, right| left.name.cmp(&right.name));
        return;
    };
    existing.eligible |= next.eligible;
    existing.shown |= next.shown;
    existing.omitted |= next.omitted;
    existing.loaded |= next.loaded;
    if existing.reason.as_deref().unwrap_or("").trim().is_empty() {
        existing.reason = next.reason;
    }
    if existing
        .omission_reason
        .as_deref()
        .unwrap_or("")
        .trim()
        .is_empty()
    {
        existing.omission_reason = next.omission_reason;
    }
    if !next.allowed_tools.is_empty() {
        existing.allowed_tools = next.allowed_tools;
    }
    if next.iteration.is_some() {
        existing.iteration = next.iteration;
    }
}

pub fn merge_skill_states(states: &mut Vec<SkillStateSnapshot>, next: Vec<SkillStateSnapshot>) {
    for state in next {
        merge_skill_state(states, state);
    }
}

pub fn merge_loaded_skill_state(
    states: &mut Vec<SkillStateSnapshot>,
    name: impl Into<String>,
    iteration: Option<u64>,
    reason: Option<String>,
    allowed_tools: Vec<String>,
) {
    let name = name.into();
    if name.trim().is_empty() {
        return;
    }
    merge_skill_state(
        states,
        SkillStateSnapshot {
            name,
            eligible: true,
            shown: false,
            omitted: false,
            loaded: true,
            reason,
            omission_reason: None,
            allowed_tools,
            iteration,
        },
    );
}

fn string_set(value: &Value, key: &str) -> BTreeSet<String> {
    value
        .get(key)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(str::to_string)
        .collect()
}

fn string_map(value: &Value, key: &str) -> BTreeMap<String, String> {
    value
        .get(key)
        .and_then(Value::as_object)
        .into_iter()
        .flat_map(|object| object.iter())
        .filter_map(|(key, value)| {
            let value = value.as_str()?.trim();
            (!key.trim().is_empty() && !value.is_empty())
                .then(|| (key.trim().to_string(), value.to_string()))
        })
        .collect()
}

fn snapshot_from_value(value: &Value) -> Option<SkillStateSnapshot> {
    let name = value.get("name").and_then(Value::as_str)?.trim();
    if name.is_empty() {
        return None;
    }
    let state = value.get("state").and_then(Value::as_str).unwrap_or("");
    Some(SkillStateSnapshot {
        name: name.to_string(),
        eligible: bool_field(value, "eligible")
            || matches!(state, "eligible" | "shown" | "omitted" | "loaded"),
        shown: bool_field(value, "shown") || matches!(state, "shown" | "loaded"),
        omitted: bool_field(value, "omitted") || state == "omitted",
        loaded: bool_field(value, "loaded") || state == "loaded",
        reason: string_field(value, "reason"),
        omission_reason: string_field(value, "omission_reason")
            .or_else(|| string_field(value, "omissionReason")),
        allowed_tools: string_list_field(value, "allowed_tools")
            .or_else(|| string_list_field(value, "allowedTools"))
            .unwrap_or_default(),
        iteration: value.get("iteration").and_then(Value::as_u64),
    })
}

fn bool_field(value: &Value, key: &str) -> bool {
    value.get(key).and_then(Value::as_bool).unwrap_or(false)
}

fn string_field(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string)
}

fn string_list_field(value: &Value, key: &str) -> Option<Vec<String>> {
    let items: Vec<String> = value
        .get(key)?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string)
        .collect();
    Some(items)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn report_snapshots_classify_visible_and_omitted_skills() {
        let report = json!({
            "rendered_names": ["zsh-scripting"],
            "omitted_names": ["python-scripting"],
            "detected_names": ["zsh-scripting", "python-scripting"],
            "external_names": ["deploy"],
            "suppressed_external_names": ["internal-only"],
            "missing_registry_names": ["missing-skill"],
            "card_reasons": {
                "zsh-scripting": "Detected shell scripts",
                "python-scripting": "Detected Python"
            },
            "suppressed_card_reasons": {
                "internal-only": "disabled for model invocation"
            }
        });

        let states = snapshots_from_activation_report(&report);

        assert_eq!(states.len(), 5);
        let zsh = states
            .iter()
            .find(|state| state.name == "zsh-scripting")
            .expect("zsh state");
        assert!(zsh.eligible);
        assert!(zsh.shown);
        assert!(!zsh.omitted);
        assert_eq!(zsh.state(), "shown");
        assert_eq!(zsh.reason.as_deref(), Some("Detected shell scripts"));

        let omitted = states
            .iter()
            .find(|state| state.name == "python-scripting")
            .expect("python state");
        assert_eq!(omitted.state(), "omitted");
        assert_eq!(omitted.omission_reason.as_deref(), Some("over card budget"));

        let suppressed = states
            .iter()
            .find(|state| state.name == "internal-only")
            .expect("suppressed state");
        assert_eq!(
            suppressed.omission_reason.as_deref(),
            Some("disabled for model invocation")
        );

        let missing = states
            .iter()
            .find(|state| state.name == "missing-skill")
            .expect("missing state");
        assert_eq!(
            missing.omission_reason.as_deref(),
            Some("missing registry entry")
        );
    }

    #[test]
    fn loaded_state_merges_with_activation_report() {
        let mut states = snapshots_from_activation_report(&json!({
            "rendered_names": ["zsh-scripting"],
            "detected_names": ["zsh-scripting"],
            "card_reasons": {"zsh-scripting": "Detected zsh"},
        }));

        merge_loaded_skill_state(
            &mut states,
            "zsh-scripting",
            Some(2),
            Some("load_skill returned body".to_string()),
            vec!["run".to_string()],
        );

        let state = states
            .iter()
            .find(|state| state.name == "zsh-scripting")
            .expect("merged state");
        assert!(state.shown);
        assert!(state.loaded);
        assert_eq!(state.state(), "loaded");
        assert_eq!(state.iteration, Some(2));
        assert_eq!(state.allowed_tools, ["run"]);
        assert_eq!(state.reason.as_deref(), Some("Detected zsh"));
        assert_eq!(state.to_snake_value()["allowed_tools"], json!(["run"]));
        assert_eq!(state.to_camel_value()["allowedTools"], json!(["run"]));
    }

    #[test]
    fn checkpoint_snapshots_parse_harn_skill_state_schema() {
        let states = snapshots_from_skill_state_checkpoint(&json!({
            "schema": "burin.skill_state.v1",
            "states": [
                {
                    "name": "zsh-scripting",
                    "state": "shown",
                    "reason": "Detected zsh"
                },
                {
                    "name": "python-scripting",
                    "state": "loaded",
                    "omissionReason": "not used",
                    "allowedTools": ["run"],
                    "iteration": 3
                }
            ]
        }));

        assert_eq!(states.len(), 2);
        assert!(states[0].eligible);
        assert!(states[0].shown);
        assert!(!states[0].loaded);
        assert_eq!(states[0].reason.as_deref(), Some("Detected zsh"));

        assert!(states[1].loaded);
        assert!(states[1].shown);
        assert_eq!(states[1].allowed_tools, ["run"]);
        assert_eq!(states[1].iteration, Some(3));
        assert_eq!(states[1].omission_reason.as_deref(), Some("not used"));
    }
}
