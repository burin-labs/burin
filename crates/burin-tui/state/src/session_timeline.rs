//! Harn-owned session observability timeline state.
//!
//! The TUI keeps this store separate from the transcript [`crate::TimelineStore`]:
//! transcript rows are local conversational UI, while these nodes come from
//! Harn's redacted `harn.session_timeline.*` ACP surface and drive observability
//! overlays such as `/timeline` and `/channels`.

use std::collections::{BTreeSet, HashMap};

pub use burin_tui_protocol::{
    HarnSessionTimelineCursor as SessionTimelineCursor,
    HarnSessionTimelineLink as SessionTimelineLink, HarnSessionTimelineNode as SessionTimelineNode,
    HarnSessionTimelineQuery as SessionTimelineQuery,
    HarnSessionTimelineReference as SessionTimelineReference,
    HarnSessionTimelineSnapshot as SessionTimelineSnapshot,
    HarnSessionTimelineUpdate as SessionTimelineUpdate,
};
use serde_json::Value;

#[derive(Clone, Debug, Default)]
pub struct SessionTimelineStore {
    session_id: Option<String>,
    subscription_id: Option<String>,
    cursor: SessionTimelineCursor,
    nodes: Vec<SessionTimelineNode>,
    indices: HashMap<String, usize>,
    loaded: bool,
    last_error: Option<String>,
}

impl SessionTimelineStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset_for_session(&mut self, session_id: impl Into<String>) {
        let session_id = session_id.into();
        *self = Self {
            session_id: Some(session_id),
            ..Self::default()
        };
    }

    pub fn clear_subscription(&mut self) {
        self.subscription_id = None;
    }

    pub fn set_subscription_id(&mut self, subscription_id: impl Into<String>) {
        self.subscription_id = Some(subscription_id.into());
    }

    pub fn session_id(&self) -> Option<&str> {
        self.session_id.as_deref()
    }

    pub fn subscription_id(&self) -> Option<&str> {
        self.subscription_id.as_deref()
    }

    pub fn is_loaded(&self) -> bool {
        self.loaded
    }

    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    pub fn record_error(&mut self, message: impl Into<String>) {
        self.last_error = Some(message.into());
    }

    pub fn cursor(&self) -> &SessionTimelineCursor {
        &self.cursor
    }

    pub fn cursor_payload(&self) -> Value {
        serde_json::json!({ "topics": self.cursor.topics })
    }

    pub fn nodes(&self) -> &[SessionTimelineNode] {
        &self.nodes
    }

    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    pub fn span_count(&self) -> usize {
        self.nodes
            .iter()
            .filter(|node| node.category == "span")
            .count()
    }

    pub fn channel_count(&self) -> usize {
        self.nodes
            .iter()
            .filter(|node| matches!(node.category.as_str(), "channel" | "channel_audit"))
            .count()
    }

    pub fn replace_snapshot_value(&mut self, value: &Value) -> Result<(), String> {
        let snapshot: SessionTimelineSnapshot = serde_json::from_value(value.clone())
            .map_err(|error| format!("invalid Harn timeline snapshot: {error}"))?;
        if let Some(session_id) = snapshot.query.session_id.clone() {
            self.session_id = Some(session_id);
        }
        self.cursor = snapshot.cursor;
        self.nodes.clear();
        self.indices.clear();
        for node in snapshot.nodes {
            self.upsert_node(node, false);
        }
        self.rebuild_children();
        self.loaded = true;
        self.last_error = None;
        Ok(())
    }

    pub fn apply_update_value(&mut self, value: &Value) -> Result<(), String> {
        let update: SessionTimelineUpdate = serde_json::from_value(value.clone())
            .map_err(|error| format!("invalid Harn timeline update: {error}"))?;
        merge_cursor(&mut self.cursor, &update.cursor);
        self.upsert_node(update.node, true);
        self.rebuild_children();
        self.loaded = true;
        self.last_error = None;
        Ok(())
    }

    pub fn tree_nodes(&self) -> Vec<(&SessionTimelineNode, usize)> {
        let mut rows = Vec::new();
        let mut visited = BTreeSet::new();
        let roots = self
            .nodes
            .iter()
            .filter(|node| {
                node.parent_id
                    .as_ref()
                    .is_none_or(|parent_id| !self.indices.contains_key(parent_id))
            })
            .map(|node| node.id.as_str())
            .collect::<Vec<_>>();
        for id in roots {
            self.push_tree_rows(id, 0, &mut visited, &mut rows);
        }
        for node in &self.nodes {
            if !visited.contains(&node.id) {
                rows.push((node, 0));
            }
        }
        rows
    }

    fn upsert_node(&mut self, mut node: SessionTimelineNode, append_zero_order: bool) {
        if node.id.is_empty() {
            return;
        }
        if let Some(index) = self.indices.get(&node.id).copied() {
            if append_zero_order && node.order == 0 {
                node.order = self.nodes[index].order;
            }
            self.nodes[index] = node;
        } else {
            if append_zero_order && node.order == 0 {
                node.order = self.next_order();
            }
            self.indices.insert(node.id.clone(), self.nodes.len());
            self.nodes.push(node);
        }
        self.nodes.sort_by(|left, right| {
            left.order
                .cmp(&right.order)
                .then_with(|| left.id.cmp(&right.id))
        });
        self.rebuild_indices();
    }

    fn next_order(&self) -> u64 {
        self.nodes
            .iter()
            .map(|node| node.order)
            .max()
            .unwrap_or(0)
            .saturating_add(1)
    }

    fn rebuild_indices(&mut self) {
        self.indices.clear();
        for (index, node) in self.nodes.iter().enumerate() {
            self.indices.insert(node.id.clone(), index);
        }
    }

    fn rebuild_children(&mut self) {
        for node in &mut self.nodes {
            node.children.clear();
        }
        let mut children_by_parent: std::collections::BTreeMap<String, Vec<String>> =
            std::collections::BTreeMap::new();
        for node in &self.nodes {
            let Some(parent_id) = node.parent_id.as_ref() else {
                continue;
            };
            if self.indices.contains_key(parent_id) {
                children_by_parent
                    .entry(parent_id.clone())
                    .or_default()
                    .push(node.id.clone());
            }
        }
        for children in children_by_parent.values_mut() {
            children.sort_by_key(|child_id| {
                self.indices
                    .get(child_id)
                    .and_then(|index| self.nodes.get(*index))
                    .map(|node| node.order)
                    .unwrap_or(u64::MAX)
            });
        }
        for (parent_id, children) in children_by_parent {
            if let Some(index) = self.indices.get(&parent_id).copied() {
                self.nodes[index].children = children;
            }
        }
    }

    fn push_tree_rows<'a>(
        &'a self,
        id: &str,
        depth: usize,
        visited: &mut BTreeSet<String>,
        rows: &mut Vec<(&'a SessionTimelineNode, usize)>,
    ) {
        if !visited.insert(id.to_string()) {
            return;
        }
        let Some(index) = self.indices.get(id).copied() else {
            return;
        };
        let node = &self.nodes[index];
        rows.push((node, depth));
        for child_id in &node.children {
            self.push_tree_rows(child_id, depth.saturating_add(1), visited, rows);
        }
    }
}

fn merge_cursor(cursor: &mut SessionTimelineCursor, update: &SessionTimelineCursor) {
    for (topic, event_id) in &update.topics {
        cursor
            .topics
            .entry(topic.clone())
            .and_modify(|current| *current = (*current).max(*event_id))
            .or_insert(*event_id);
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use serde_json::json;

    use super::*;

    #[test]
    fn generated_contract_decodes_cross_surface_golden_sequence() {
        let snapshot: SessionTimelineSnapshot = serde_json::from_str(include_str!(
            "../../../../fixtures/session-timeline-golden.json"
        ))
        .expect("shared golden must decode through Harn's generated Rust contract");

        let sequence = snapshot
            .nodes
            .iter()
            .map(|node| {
                (
                    node.id.as_str(),
                    node.kind.as_str(),
                    node.status.as_str(),
                    node.order,
                )
            })
            .collect::<Vec<_>>();
        assert_eq!(
            sequence,
            vec![
                (
                    "session:session-golden:run:run-1:turn:turn-1:message:user",
                    "message",
                    "completed",
                    0,
                ),
                (
                    "session:session-golden:run:run-1:turn:turn-1:message:assistant",
                    "message",
                    "completed",
                    1,
                ),
                (
                    "session:session-golden:run:run-1:turn:turn-1:tool:tool-1",
                    "tool_result",
                    "completed",
                    2,
                ),
                (
                    "session:session-golden:run:run-1:turn:turn-1:terminal",
                    "terminal",
                    "completed",
                    3,
                ),
            ]
        );
    }

    #[test]
    fn streamed_semantic_updates_reach_visible_store_under_100ms_p95() {
        let mut store = SessionTimelineStore::new();
        store.reset_for_session("session-latency");
        let mut latencies = Vec::new();
        // Updates treat order 0 as "unset" and auto-assign, so streamed
        // fixtures must use 1-based orders (matching Harn's wire contract).
        for order in 1_u64..=200 {
            let update = json!({
                "schemaVersion": 1,
                "cursor": { "topics": { "session:session-latency": order } },
                "node": {
                    "id": format!("session:session-latency:event:{order}"),
                    "children": [],
                    "category": "message",
                    "kind": "message",
                    "name": format!("message {order}"),
                    "status": "completed",
                    "attributes": { "role": "assistant" },
                    "references": [],
                    "links": [],
                    "order": order
                }
            });
            let started = Instant::now();
            store
                .apply_update_value(&update)
                .expect("generated streamed update");
            latencies.push(started.elapsed());
            assert_eq!(store.nodes().last().map(|node| node.order), Some(order));
        }
        latencies.sort_unstable();
        let p95 = latencies[latencies.len() * 95 / 100];
        assert!(
            p95 < Duration::from_millis(100),
            "stream event-to-visible p95 was {p95:?}"
        );
    }

    #[test]
    fn snapshot_rebuilds_nested_span_children() {
        let mut store = SessionTimelineStore::new();
        store
            .replace_snapshot_value(&json!({
                "schemaVersion": 1,
                "query": { "sessionId": "sess-1" },
                "cursor": { "topics": { "observability.agent_events.sess-1": 4 } },
                "nodes": [
                    {
                        "id": "span:t:2",
                        "parentId": "span:t:1",
                        "category": "span",
                        "kind": "tool",
                        "name": "read",
                        "status": "completed",
                        "order": 1
                    },
                    {
                        "id": "span:t:1",
                        "category": "span",
                        "kind": "session",
                        "name": "turn",
                        "status": "completed",
                        "order": 0
                    }
                ]
            }))
            .expect("snapshot");

        let rows = store.tree_nodes();
        assert_eq!(rows[0].0.id, "span:t:1");
        assert_eq!(rows[0].1, 0);
        assert_eq!(rows[1].0.id, "span:t:2");
        assert_eq!(rows[1].1, 1);
        assert_eq!(store.nodes()[0].children, vec!["span:t:2"]);
    }

    #[test]
    fn update_merges_cursor_and_preserves_channel_links() {
        let mut store = SessionTimelineStore::new();
        store.reset_for_session("sess-1");
        store
            .apply_update_value(&json!({
                "schemaVersion": 1,
                "cursor": { "topics": { "lifecycle.channel.audit": 9 } },
                "node": {
                    "id": "channel_receipt:evt-1:match:trig-1",
                    "category": "channel_audit",
                    "kind": "harn.channel_match_receipt.v1",
                    "name": "deploys",
                    "status": "completed",
                    "order": 1,
                    "links": [
                        {
                            "kind": "channel_emit",
                            "targetId": "channel_receipt:evt-1:emit",
                            "eventId": "evt-1"
                        }
                    ]
                }
            }))
            .expect("update");

        assert_eq!(store.cursor().topics["lifecycle.channel.audit"], 9);
        assert_eq!(store.channel_count(), 1);
        assert_eq!(store.nodes()[0].links[0].kind, "channel_emit");
    }
}
