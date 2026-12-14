//! Active skill state surfaced by Harn session updates.
//!
//! Harn owns matching and scope decisions; the TUI only mirrors the small
//! receipt needed by chrome, overlays, and tests. Keeping this in the shared
//! state crate avoids app-local duplicates as skill UI expands.

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ActiveSkillSnapshot {
    pub name: String,
    pub iteration: u64,
    pub reason: Option<String>,
    pub allowed_tools: Vec<String>,
}

impl ActiveSkillSnapshot {
    pub fn new(name: impl Into<String>, iteration: u64, reason: Option<String>) -> Self {
        Self {
            name: name.into(),
            iteration,
            reason,
            allowed_tools: Vec::new(),
        }
    }

    pub fn with_allowed_tools(mut self, allowed_tools: Vec<String>) -> Self {
        self.allowed_tools = allowed_tools;
        self
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ActiveSkillStore {
    skills: Vec<ActiveSkillSnapshot>,
}

impl ActiveSkillStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn items(&self) -> &[ActiveSkillSnapshot] {
        &self.skills
    }

    pub fn is_empty(&self) -> bool {
        self.skills.is_empty()
    }

    pub fn clear(&mut self) {
        self.skills.clear();
    }

    pub fn activate(&mut self, name: impl Into<String>, iteration: u64, reason: Option<String>) {
        let name = name.into();
        if name.trim().is_empty() {
            return;
        }
        let allowed_tools = self
            .skills
            .iter()
            .find(|skill| skill.name == name)
            .map(|skill| skill.allowed_tools.clone())
            .unwrap_or_default();
        self.skills.retain(|skill| skill.name != name);
        self.skills.push(
            ActiveSkillSnapshot::new(name, iteration, reason).with_allowed_tools(allowed_tools),
        );
    }

    pub fn deactivate(&mut self, name: &str) {
        self.skills.retain(|skill| skill.name != name);
    }

    pub fn scope_tools(&mut self, name: impl Into<String>, allowed_tools: Vec<String>) {
        let name = name.into();
        if name.trim().is_empty() {
            return;
        }
        if let Some(skill) = self.skills.iter_mut().find(|skill| skill.name == name) {
            skill.allowed_tools = allowed_tools;
            return;
        }
        self.skills
            .push(ActiveSkillSnapshot::new(name, 0, None).with_allowed_tools(allowed_tools));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn activation_replaces_existing_snapshot_and_preserves_scope() {
        let mut store = ActiveSkillStore::new();
        store.activate("zsh-scripting", 1, Some("shell task".into()));
        store.scope_tools("zsh-scripting", vec!["run".into(), "edit".into()]);
        store.activate("zsh-scripting", 2, Some("detected zsh".into()));

        assert_eq!(store.items().len(), 1);
        let skill = &store.items()[0];
        assert_eq!(skill.name, "zsh-scripting");
        assert_eq!(skill.iteration, 2);
        assert_eq!(skill.reason.as_deref(), Some("detected zsh"));
        assert_eq!(skill.allowed_tools, ["run", "edit"]);
    }

    #[test]
    fn scope_event_before_activation_still_surfaces_skill() {
        let mut store = ActiveSkillStore::new();
        store.scope_tools("git", vec!["run".into()]);

        assert_eq!(store.items().len(), 1);
        assert_eq!(store.items()[0].name, "git");
        assert_eq!(store.items()[0].allowed_tools, ["run"]);
    }
}
