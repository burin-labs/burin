//! FIFO approval queue — a light port of the TS
//! `tui/src/state/queue-store.ts` FIFO, recast for the approval flow the task
//! asks for (`ApprovalQueue` of pending approval items + drain / resolve).
//!
//! The TS `QueueStore` is a deliberately tiny FIFO of `PromptSubmission`s with
//! `enqueue` / `dequeueNext` (FIFO drain) / `popLast` (LIFO edit) / `clear`.
//! Production steering now goes through harn delivery prompts; the store
//! remains a pure local FIFO. This port keeps that pure FIFO shape but the
//! queued element is an [`ApprovalItem`] (an approval request) rather than a
//! prompt submission, matching the task's framing.
//!
//! Parity notes / deviations from the TS source:
//! - `enqueue` mirrors `enqueue` (push to tail).
//! - `drain_next` mirrors `dequeueNext` (pop the head; `None` when empty).
//! - `pop_last` mirrors `popLast` (pop the tail; for an "edit my last" verb).
//! - `clear` mirrors `clear`.
//! - `resolve` is new: remove a specific queued item by id (an approval can be
//!   granted/denied out of FIFO order). The TS store had no per-id removal
//!   because prompt submissions were anonymous; approval items carry an id.

use std::collections::VecDeque;

/// One pending approval request. Light element type for the FIFO.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalItem {
    /// Stable id (e.g. the tool-call id awaiting approval).
    pub id: String,
    /// Tool name the approval is for (`run`, `edit`, …).
    pub tool_name: String,
    /// One-line summary of what is being approved.
    pub summary: String,
}

impl ApprovalItem {
    /// Construct an approval item.
    pub fn new(
        id: impl Into<String>,
        tool_name: impl Into<String>,
        summary: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            tool_name: tool_name.into(),
            summary: summary.into(),
        }
    }
}

/// Owned FIFO of pending approval items. Held by the app and mutated via `&mut`.
#[derive(Debug, Default, Clone)]
pub struct ApprovalQueue {
    items: VecDeque<ApprovalItem>,
}

impl ApprovalQueue {
    /// Create an empty queue.
    pub fn new() -> Self {
        Self::default()
    }

    /// Enqueue an approval item at the tail. Mirrors `enqueue`.
    pub fn enqueue(&mut self, item: ApprovalItem) {
        self.items.push_back(item);
    }

    /// Drain the head of the FIFO. Mirrors `dequeueNext`; `None` when empty.
    pub fn drain_next(&mut self) -> Option<ApprovalItem> {
        self.items.pop_front()
    }

    /// Pop the most-recently-enqueued item. Mirrors `popLast`; `None` when empty.
    pub fn pop_last(&mut self) -> Option<ApprovalItem> {
        self.items.pop_back()
    }

    /// Resolve (remove) a specific queued item by id — an approval may be
    /// granted/denied out of FIFO order. Returns the removed item, or `None`
    /// when no item with that id is queued.
    pub fn resolve(&mut self, id: &str) -> Option<ApprovalItem> {
        let index = self.items.iter().position(|item| item.id == id)?;
        self.items.remove(index)
    }

    /// Peek the head without draining it.
    pub fn front(&self) -> Option<&ApprovalItem> {
        self.items.front()
    }

    /// Number of queued items.
    pub fn len(&self) -> usize {
        self.items.len()
    }

    /// `true` when the queue is empty.
    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// Iterate queued items front-to-back.
    pub fn iter(&self) -> impl Iterator<Item = &ApprovalItem> {
        self.items.iter()
    }

    /// Empty the queue. Mirrors `clear` / `resetQueueStore`.
    pub fn clear(&mut self) {
        self.items.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str) -> ApprovalItem {
        ApprovalItem::new(id, "run", format!("approve {id}"))
    }

    #[test]
    fn enqueue_then_drain_is_fifo() {
        let mut queue = ApprovalQueue::new();
        queue.enqueue(item("a"));
        queue.enqueue(item("b"));
        queue.enqueue(item("c"));
        assert_eq!(queue.len(), 3);
        assert_eq!(queue.drain_next().map(|i| i.id), Some("a".to_string()));
        assert_eq!(queue.drain_next().map(|i| i.id), Some("b".to_string()));
        assert_eq!(queue.drain_next().map(|i| i.id), Some("c".to_string()));
        assert!(queue.drain_next().is_none());
        assert!(queue.is_empty());
    }

    #[test]
    fn pop_last_is_lifo() {
        let mut queue = ApprovalQueue::new();
        queue.enqueue(item("a"));
        queue.enqueue(item("b"));
        assert_eq!(queue.pop_last().map(|i| i.id), Some("b".to_string()));
        assert_eq!(queue.pop_last().map(|i| i.id), Some("a".to_string()));
        assert!(queue.pop_last().is_none());
    }

    #[test]
    fn resolve_removes_out_of_order() {
        let mut queue = ApprovalQueue::new();
        queue.enqueue(item("a"));
        queue.enqueue(item("b"));
        queue.enqueue(item("c"));
        let removed = queue.resolve("b");
        assert_eq!(removed.map(|i| i.id), Some("b".to_string()));
        assert_eq!(queue.len(), 2);
        // FIFO order of the remaining items is preserved.
        let ids: Vec<&str> = queue.iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, ["a", "c"]);
        assert!(queue.resolve("missing").is_none());
    }

    #[test]
    fn front_peeks_without_draining() {
        let mut queue = ApprovalQueue::new();
        queue.enqueue(item("a"));
        assert_eq!(queue.front().map(|i| i.id.as_str()), Some("a"));
        assert_eq!(queue.len(), 1);
    }

    #[test]
    fn clear_empties() {
        let mut queue = ApprovalQueue::new();
        queue.enqueue(item("a"));
        queue.clear();
        assert!(queue.is_empty());
        assert!(queue.drain_next().is_none());
    }
}
