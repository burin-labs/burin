//! Shared skill-state snapshots for TUI/headless/portal surfaces.
//!
//! Harn owns skill matching and activation. This module only normalizes the
//! skill-state checkpoint plus runtime lifecycle receipts into a compact
//! display/persistence shape.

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
    fn loaded_state_merges_with_a_shown_skill() {
        let mut states = snapshots_from_skill_state_checkpoint(&json!({
            "states": [{"name": "zsh-scripting", "state": "shown", "reason": "Detected zsh"}],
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
