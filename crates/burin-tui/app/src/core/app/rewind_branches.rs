//! The `‹ 2/3 ›` branch switcher. A rewind forks the conversation, so the
//! original and every fork taken from it, or from a fork, form one tree of
//! branches. Harn's session store records each fork's parent, which is all
//! the tree needs. Switching loads a conversation; files stay as they are.

use burin_tui_engine::AcpClientTransport;
use burin_tui_util::session_catalog::{self, SessionCatalogEntry};

use super::App;

/// The active conversation's place in its tree of branches.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Branches {
    /// The tree in order: each conversation, then its forks oldest first,
    /// each followed by its own forks.
    ids: Vec<String>,
    current: usize,
}

impl Branches {
    /// One-based position and branch count, as the header shows them.
    pub fn position(&self) -> (usize, usize) {
        (self.current + 1, self.ids.len())
    }

    /// The tree `current` belongs to, from its top-most ancestor down.
    /// Subagent sessions also name a parent but are not branches.
    pub(crate) fn of(entries: &[SessionCatalogEntry], current: &str) -> Option<Self> {
        let branch = |id: &str| {
            entries
                .iter()
                .find(|entry| entry.id == id && entry.session_type.as_deref() != Some("subagent"))
        };
        let mut root = branch(current)?;
        let mut seen = vec![root.id.as_str()];
        while let Some(parent) = root.parent_session_id.as_deref().and_then(branch) {
            if seen.contains(&parent.id.as_str()) {
                break;
            }
            seen.push(parent.id.as_str());
            root = parent;
        }
        let mut ids = Vec::new();
        let mut stack = vec![root];
        while let Some(entry) = stack.pop() {
            if ids.contains(&entry.id) {
                continue;
            }
            ids.push(entry.id.clone());
            let mut forks: Vec<&SessionCatalogEntry> = entries
                .iter()
                .filter(|child| child.parent_session_id.as_deref() == Some(entry.id.as_str()))
                .filter(|child| branch(&child.id).is_some())
                .collect();
            forks.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(b.id.cmp(&a.id)));
            stack.extend(forks);
        }
        if ids.len() < 2 {
            return None;
        }
        let current = ids.iter().position(|id| id == current)?;
        Some(Self { ids, current })
    }
}

impl App {
    /// Re-read the active conversation's branch tree from Harn's session store.
    pub fn refresh_branches(&mut self) {
        self.rewind.branches = self.session_id.as_deref().and_then(|current| {
            let family = session_catalog::load_session_family(&self.project_root, current).ok()?;
            Branches::of(&family, current)
        });
    }

    pub(crate) fn branch_position(&self) -> Option<(usize, usize)> {
        self.rewind.branches.as_ref().map(Branches::position)
    }

    /// Load the previous (`-1`) or next (`1`) sibling branch.
    pub(crate) fn switch_branch(
        &mut self,
        transport: &dyn AcpClientTransport,
        step: isize,
    ) -> Result<(), String> {
        let Some(branches) = self.rewind.branches.as_ref() else {
            return Err(
                "This conversation has no other branches. Esc Esc rewinds to make one.".to_string(),
            );
        };
        let Some(target) = branches
            .current
            .checked_add_signed(step)
            .filter(|index| *index < branches.ids.len())
        else {
            let (position, count) = branches.position();
            return Err(format!("Already on branch {position} of {count}."));
        };
        let id = branches.ids[target].clone();
        let label = format!("branch {} of {}", target + 1, branches.ids.len());
        self.request_session_load(transport, &id, &label)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str, parent: Option<&str>, kind: &str, created: &str) -> SessionCatalogEntry {
        SessionCatalogEntry {
            id: id.to_string(),
            short_id: id.to_string(),
            title: None,
            created_at: Some(created.to_string()),
            updated_at: None,
            status: None,
            model: None,
            provider: None,
            token_count: None,
            cost_usd_micros: None,
            message_count: None,
            last_run_record_path: None,
            parent_session_id: parent.map(str::to_string),
            session_type: Some(kind.to_string()),
            path: Default::default(),
        }
    }

    #[test]
    fn forks_are_siblings_of_the_conversation_they_came_from_and_subagents_are_not() {
        let entries = vec![
            entry("fork-b", Some("root"), "user", "2026-10-30T10:02:00Z"),
            entry("root", None, "user", "2026-10-30T10:00:00Z"),
            entry("helper", Some("root"), "subagent", "2026-10-30T10:01:00Z"),
            entry("fork-a", Some("root"), "user", "2026-10-30T10:01:30Z"),
            entry("other", None, "user", "2026-10-30T09:00:00Z"),
        ];
        let from_fork = Branches::of(&entries, "fork-b").expect("family");
        assert_eq!(from_fork.ids, ["root", "fork-a", "fork-b"]);
        assert_eq!(from_fork.position(), (3, 3));
        assert_eq!(
            Branches::of(&entries, "root").expect("family").position(),
            (1, 3)
        );
        assert_eq!(
            Branches::of(&entries, "other"),
            None,
            "no forks, no switcher"
        );
        assert_eq!(
            Branches::of(&entries, "helper"),
            None,
            "a subagent is not a branch of its parent"
        );
    }

    #[test]
    fn a_fork_of_a_fork_stays_reachable_from_every_branch_in_the_tree() {
        let entries = vec![
            entry("root", None, "user", "2026-10-30T10:00:00Z"),
            entry("fork-a", Some("root"), "user", "2026-10-30T10:01:00Z"),
            entry("fork-b", Some("root"), "user", "2026-10-30T10:02:00Z"),
            entry("fork-a1", Some("fork-a"), "user", "2026-10-30T10:03:00Z"),
        ];
        for (current, position) in [("root", 1), ("fork-a", 2), ("fork-a1", 3), ("fork-b", 4)] {
            let branches = Branches::of(&entries, current).expect("tree");
            assert_eq!(branches.ids, ["root", "fork-a", "fork-a1", "fork-b"]);
            assert_eq!(branches.position(), (position, 4), "{current}");
        }
    }
}
