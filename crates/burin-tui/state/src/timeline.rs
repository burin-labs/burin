//! Sequence-ordered transcript state.
//!
//! The TUI renders locally-created events (notices), assistant/user messages,
//! and tool calls as one append-only stream. A monotonic sequence number is the
//! ordering key; timestamps are display metadata only.

use std::collections::{HashMap, VecDeque};
use std::time::SystemTime;

use crate::{
    DraftState, Message, MessageRole, ToolAuthorization, ToolCallEntry, ToolResultSpool, ToolStatus,
};

/// Default cap for resident tool output/detail previews. Full outputs above the
/// spool threshold are still written to disk by the app layer.
pub const DEFAULT_TOOL_RESULT_CAP_BYTES: usize = 64 * 1024 * 1024;

const TOOL_RESULT_CAP_ENV: &str = "BURIN_TUI_TOOL_RESULT_CAP_BYTES";

mod item;
pub use item::{Notice, NoticeLevel, PurposeLabel, RuntimeAdvisory, TimelineItem, TimelineKind};

/// The app-owned transcript timeline.
#[derive(Debug, Clone)]
pub struct TimelineStore {
    items: Vec<TimelineItem>,
    next_seq: u64,
    next_message_id: u64,
    /// Stable row identity -> `items` index. A row keeps its identity for its
    /// whole lifetime and across turn boundaries, so past-turn tool rows stay
    /// addressable for `/expand`, `/peek`, and `/restore`. Rebuilt only when a
    /// row is removed (`ParseAborted`), which shifts indices.
    tool_rows: HashMap<u64, usize>,
    /// Harn tool-call id -> stable row identity, scoped to the CURRENT turn.
    /// Harn restarts tool-call ids per turn (`tc_1`, `tc_3`, ...); clearing this
    /// at each turn boundary ([`Self::begin_turn`]) makes a reused id in a new
    /// turn mint a FRESH row instead of mutating the previous turn's row — the
    /// fix for cross-turn row collisions where a new turn's status updates
    /// overwrote a prior turn's tool card.
    live_tool_ids: HashMap<String, u64>,
    next_tool_row_key: u64,
    streaming_visible_text: String,
    /// The turn's cumulative text is still being written, even when the
    /// segment that last received it was closed at a model-call boundary.
    /// Only the end of the turn resets the cumulative string.
    turn_text_open: bool,
    /// Text of this turn's segments already closed, in order. The turn-wide
    /// cumulative string Harn may send is this plus the open segment's text.
    turn_closed_text: String,
    /// The model call writing the open segment, when the source names it.
    open_call: Option<String>,
    tool_result_resident_cap_bytes: usize,
    tool_result_resident_bytes: usize,
    tool_result_lru: VecDeque<u64>,
    tool_result_evictions: usize,
    /// Rows whose approval card was closed by the most recent answer, newest
    /// answer only. The approval plumbing learns whether the answer granted or
    /// denied AFTER the card has left the modal, so the close has to remember
    /// which rows it touched or the decision has nowhere to land. Cleared by
    /// the next close and by a turn boundary.
    answered_approval_rows: Vec<u64>,
}

impl Default for TimelineStore {
    fn default() -> Self {
        Self::with_tool_result_resident_cap_bytes(DEFAULT_TOOL_RESULT_CAP_BYTES)
    }
}

impl TimelineStore {
    /// Create an empty timeline.
    pub fn new() -> Self {
        Self::default()
    }

    /// Create an empty timeline with the resident result cap resolved from
    /// `BURIN_TUI_TOOL_RESULT_CAP_BYTES`. A value of `0` drops output/detail
    /// previews immediately while preserving the row and spool metadata.
    pub fn from_env() -> Self {
        Self::with_tool_result_resident_cap_bytes(tool_result_cap_bytes_from_env())
    }

    /// Create an empty timeline with an explicit resident preview cap.
    pub fn with_tool_result_resident_cap_bytes(cap_bytes: usize) -> Self {
        Self {
            items: Vec::new(),
            next_seq: 0,
            next_message_id: 0,
            tool_rows: HashMap::new(),
            live_tool_ids: HashMap::new(),
            next_tool_row_key: 0,
            streaming_visible_text: String::new(),
            turn_text_open: false,
            turn_closed_text: String::new(),
            open_call: None,
            tool_result_resident_cap_bytes: cap_bytes,
            tool_result_resident_bytes: 0,
            tool_result_lru: VecDeque::new(),
            tool_result_evictions: 0,
            answered_approval_rows: Vec::new(),
        }
    }

    /// Borrow timeline items in insertion order.
    pub fn items(&self) -> &[TimelineItem] {
        &self.items
    }

    /// Iterate timeline items in insertion order.
    pub fn iter(&self) -> std::slice::Iter<'_, TimelineItem> {
        self.items.iter()
    }

    /// Number of timeline items.
    pub fn len(&self) -> usize {
        self.items.len()
    }

    /// True when the timeline holds no renderable items.
    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// Configured cap for resident output/detail previews.
    pub fn tool_result_resident_cap_bytes(&self) -> usize {
        self.tool_result_resident_cap_bytes
    }

    /// Current resident bytes for output/detail preview strings.
    pub fn tool_result_resident_bytes(&self) -> usize {
        self.tool_result_resident_bytes
    }

    /// Number of tool rows whose resident output/detail previews were evicted.
    pub fn tool_result_evictions(&self) -> usize {
        self.tool_result_evictions
    }

    /// Number of message items in the timeline.
    pub fn message_count(&self) -> usize {
        self.messages().count()
    }

    /// Borrow messages in timeline order.
    pub fn messages(&self) -> impl Iterator<Item = &Message> {
        self.items.iter().filter_map(|item| match &item.kind {
            TimelineKind::Message(message) => Some(message),
            _ => None,
        })
    }

    /// Borrow messages in timeline order paired with their real event time (the
    /// instant the item was appended). Used by the conversation writer so each
    /// persisted message carries its OWN timestamp instead of one synthesized
    /// value for the whole turn (burin#4815).
    pub fn messages_with_ts(&self) -> impl Iterator<Item = (&Message, SystemTime)> {
        self.items.iter().filter_map(|item| match &item.kind {
            TimelineKind::Message(message) => Some((message, item.ts)),
            _ => None,
        })
    }

    /// Borrow tool calls in timeline order.
    pub fn tool_calls(&self) -> impl Iterator<Item = &ToolCallEntry> {
        self.items.iter().filter_map(|item| match &item.kind {
            TimelineKind::ToolCall(entry) => Some(entry.as_ref()),
            _ => None,
        })
    }

    /// Borrow the CURRENT turn's tool call for harn `id`. Resolves through the
    /// per-turn id map, so after a turn boundary a reused id refers to the new
    /// turn's row, never a prior turn's.
    pub fn tool_call(&self, id: &str) -> Option<&ToolCallEntry> {
        let row_key = *self.live_tool_ids.get(id)?;
        self.tool_entry_by_key(row_key)
    }

    /// Borrow a tool call by its stable [`ToolCallEntry::row_key`], regardless of
    /// which turn it belongs to.
    pub fn tool_call_by_row_key(&self, row_key: u64) -> Option<&ToolCallEntry> {
        self.tool_entry_by_key(row_key)
    }

    /// Count transcript messages before the tool row with `row_key`. This is the
    /// `session/truncate.keepFirst` value that restores the conversation to the
    /// prefix before that row. Keyed on the stable row identity so a rewind
    /// targets the exact resolved row, not the first same-`id` row from an
    /// earlier turn.
    pub fn message_count_before_tool_call(&self, row_key: u64) -> Option<usize> {
        let mut messages = 0;
        for item in &self.items {
            if let TimelineKind::ToolCall(entry) = &item.kind {
                if entry.row_key == row_key {
                    return Some(messages);
                }
            }
            if matches!(item.kind, TimelineKind::Message(_)) {
                messages += 1;
            }
        }
        None
    }

    /// Append a finalized message and return its id.
    pub fn append_message(&mut self, role: MessageRole, text: impl Into<String>) -> String {
        self.append_message_at(role, text, SystemTime::now())
    }

    /// Update the visible text of a user message that was replaced before delivery.
    pub fn replace_user_message(&mut self, id: &str, text: &str) -> bool {
        for item in &mut self.items {
            if let TimelineKind::Message(message) = &mut item.kind {
                if message.id == id && message.role == MessageRole::User {
                    message.text = text.to_string();
                    return true;
                }
            }
        }
        false
    }

    /// Retract a withdrawn message.
    pub fn retract_message(&mut self, id: &str) -> bool {
        self.items
            .iter()
            .position(|i| matches!(&i.kind, TimelineKind::Message(m) if m.id == id))
            .map(|index| {
                self.items.remove(index);
                self.rebuild_tool_rows();
            })
            .is_some()
    }

    /// Begin a streaming assistant segment and return its id.
    pub fn begin_streaming(&mut self) -> String {
        self.begin_streaming_at(SystemTime::now())
    }

    /// Append an incremental assistant delta. If a tool call or notice was
    /// inserted since the previous delta, this starts a new assistant segment so
    /// visual order remains chronological.
    pub fn push_delta(&mut self, delta: &str) -> bool {
        self.push_delta_at(delta, SystemTime::now())
    }

    /// Adopt cumulative assistant text from harn. Only the newly-visible suffix
    /// is appended to the current assistant segment. If harn corrects the
    /// cumulative text by removing a suffix, trim the active streaming segment
    /// so renderer-side filters can retract protocol/control tails.
    pub fn set_streaming_text(&mut self, text: &str) -> bool {
        self.set_streaming_text_at(text, SystemTime::now())
    }

    /// The text of this turn's last assistant segment, or `None` before the
    /// turn has one. A turn starts at its user message.
    pub fn last_assistant_segment_text(&self) -> Option<&str> {
        for item in self.items.iter().rev() {
            if let TimelineKind::Message(message) = &item.kind {
                match message.role {
                    MessageRole::Assistant => return Some(message.text.as_str()),
                    MessageRole::User => return None,
                    _ => {}
                }
            }
        }
        None
    }

    /// Borrow the full assistant text observed in the current streaming turn.
    pub fn streaming_visible_text(&self) -> &str {
        &self.streaming_visible_text
    }

    /// Finalize every streaming assistant segment in the active turn.
    pub fn finish_streaming(&mut self) -> Option<String> {
        let mut last_id = None;
        for item in &mut self.items {
            if let TimelineKind::Message(message) = &mut item.kind {
                if message.streaming {
                    message.streaming = false;
                    last_id = Some(message.id.clone());
                }
            }
        }
        if last_id.is_some() || self.turn_text_open {
            self.streaming_visible_text.clear();
        }
        self.turn_text_open = false;
        self.turn_closed_text.clear();
        self.open_call = None;
        last_id
    }

    /// Close the assistant segment the last model call wrote, so the next call's
    /// text opens a segment of its own.
    ///
    /// Harn's visible text is cumulative across the turn: each call's text is
    /// appended to the last with no separator. Without a boundary the reply
    /// after a tool call ran on from the sentence before it ("…to
    /// finish:The command has completed…") whenever nothing visible sat
    /// between them, and the earlier segment kept its live caret. The
    /// cumulative bookkeeping is kept, so the next text still resolves to only
    /// what is new.
    pub fn close_streaming_segment(&mut self) -> bool {
        let mut closed = false;
        for item in self.items.iter_mut() {
            if let TimelineKind::Message(message) = &mut item.kind {
                if message.role == MessageRole::Assistant && message.streaming {
                    message.streaming = false;
                    self.turn_closed_text.push_str(&message.text);
                    closed = true;
                }
            }
        }
        self.open_call = None;
        closed
    }

    /// Set the whole text of the segment the model call `call_id` is writing.
    ///
    /// Harn reports each call's visible text in full (`visible_text`), which is
    /// idempotent where its deltas are not: when the done sentinel is stripped,
    /// the "delta" it sends is the cleaned text again, and appending it repeated
    /// the reply. A different call closes the open segment and opens its own.
    pub fn set_call_text(&mut self, call_id: Option<&str>, text: &str) -> bool {
        self.set_call_text_at(call_id, text, SystemTime::now())
    }

    /// Record the completed turn's wall-clock (in ms) on the assistant message
    /// with `id` — the last segment finalized by [`Self::finish_streaming`]. The
    /// transcript renders it as the `Burin · worked for 36s` header suffix. No-op
    /// if the id no longer resolves to a message (e.g. cleared mid-turn).
    pub fn set_message_turn_duration(&mut self, id: &str, duration_ms: u64) {
        for item in &mut self.items {
            if let TimelineKind::Message(message) = &mut item.kind {
                if message.id == id {
                    message.turn_duration_ms = Some(duration_ms);
                    return;
                }
            }
        }
    }

    /// Record where the completion check stands on the last assistant segment.
    ///
    /// Targets the LAST assistant segment, which is the one the check read.
    /// Returns whether a segment was found, so a caller can tell "recorded it"
    /// from "there was no reply to record it against" rather than assuming
    /// (bc#8747).
    pub fn set_last_assistant_draft_state(&mut self, state: DraftState) -> bool {
        for item in self.items.iter_mut().rev() {
            if let TimelineKind::Message(message) = &mut item.kind {
                if message.role == MessageRole::Assistant {
                    message.draft_state = state;
                    return true;
                }
            }
        }
        false
    }

    /// True while at least one assistant segment is still streaming.
    pub fn is_streaming(&self) -> bool {
        self.items.iter().any(|item| {
            matches!(
                &item.kind,
                TimelineKind::Message(message) if message.streaming
            )
        })
    }

    /// Push a local info notice into scrollback.
    pub fn push_notice(&mut self, text: impl Into<String>) {
        self.push_notice_at(text, NoticeLevel::Info, SystemTime::now());
    }

    /// Push a hard-failure notice into scrollback, rendered distinctly from
    /// ordinary info notices and assistant prose (burin#4814).
    pub fn push_error_notice(&mut self, text: impl Into<String>) {
        self.push_notice_at(text, NoticeLevel::Error, SystemTime::now());
    }

    /// Push a purpose-label heading into scrollback. Duplicate consecutive
    /// headings are dropped: an agent that repeats the same purpose across
    /// turns means one section, not two identical headings.
    pub fn push_purpose_label(&mut self, text: impl Into<String>, inferred: bool) {
        let text = text.into();
        if text.trim().is_empty() {
            return;
        }
        if let Some(TimelineKind::PurposeLabel(previous)) = self.last_purpose_label_kind() {
            if previous.text == text {
                return;
            }
        }
        self.push_kind_at(
            TimelineKind::PurposeLabel(PurposeLabel { text, inferred }),
            SystemTime::now(),
        );
    }

    /// The trailing heading, if the last item is one. Deliberately not a search
    /// backwards: once anything has been drawn under a heading, repeating its
    /// words opens a real second section rather than duplicating the first.
    fn last_purpose_label_kind(&self) -> Option<&TimelineKind> {
        match self.items.last() {
            Some(item) if matches!(item.kind, TimelineKind::PurposeLabel(_)) => Some(&item.kind),
            _ => None,
        }
    }

    /// Open a new agent turn's tool-call namespace. Harn restarts tool-call ids
    /// per turn, so this clears the per-turn id->row map: a reused id in the new
    /// turn then mints a fresh row instead of mutating the previous turn's row.
    /// Existing rows are untouched and stay addressable by their `row_key`.
    /// Called at each fresh `session/prompt` (not on mid-turn steer/inject,
    /// whose ids continue the same turn).
    pub fn begin_turn(&mut self) {
        self.live_tool_ids.clear();
    }

    /// Begin or promote a tool call at its first observable timeline position.
    pub fn begin_tool_call(&mut self, id: &str, name: &str) {
        self.begin_tool_call_at(id, name, SystemTime::now());
    }

    /// Update a call's status, creating a placeholder if the update arrives
    /// before the begin envelope.
    pub fn update_tool_status(&mut self, id: &str, status: ToolStatus) -> ToolStatus {
        let now = SystemTime::now();
        let row_key = self.ensure_live_row(id, now);
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.status = status;
        // Mark the start of the action clock the first time the call is observed
        // running, so a call promoted via a bare status update (no begin
        // envelope) still gets a duration on completion.
        if status == ToolStatus::Running {
            entry.started_at.get_or_insert(now);
        }
        status
    }

    /// Mark that an approval card was raised for the call `id`. The row's
    /// per-action clock keeps running while the user decides; the time spent on
    /// the card is folded out of [`ToolCallEntry::duration`] once the card is
    /// answered via [`Self::end_tool_approval_waits`]. Creates a placeholder row
    /// if the card arrives before the call's begin envelope.
    pub fn begin_tool_approval_wait(&mut self, id: &str) {
        self.begin_tool_approval_wait_at(id, SystemTime::now());
    }

    pub(crate) fn begin_tool_approval_wait_at(&mut self, id: &str, at: SystemTime) {
        let row_key = self.ensure_live_row(id, at);
        self.tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call")
            .begin_approval_wait_at(at);
    }

    /// Close every open approval wait, folding the elapsed time into the owning
    /// rows. The interactive surface shows at most one card at a time, so the
    /// answer to "the" pending card closes whatever wait is open without the
    /// approval plumbing having to carry the tool-call id back. Returns the
    /// number of rows whose wait was closed.
    pub fn end_tool_approval_waits(&mut self) -> usize {
        self.end_tool_approval_waits_at(SystemTime::now())
    }

    pub(crate) fn end_tool_approval_waits_at(&mut self, at: SystemTime) -> usize {
        let mut closed = 0;
        let mut answered = Vec::new();
        for item in &mut self.items {
            let TimelineKind::ToolCall(entry) = &mut item.kind else {
                continue;
            };
            if entry.approval_wait_started_at.is_some() {
                entry.end_approval_wait_at(at);
                answered.push(entry.row_key);
                closed += 1;
            }
        }
        self.answered_approval_rows = answered;
        closed
    }

    /// Record how the rows just answered came to be allowed to run.
    ///
    /// Called after [`Self::end_tool_approval_waits`], because only then is the
    /// decision known. Returns how many rows were stamped, which is zero for a
    /// client-originated card that never opened a wait, and zero for a denial,
    /// where the caller passes nothing because the work did not happen.
    pub fn authorize_answered_tool_calls(&mut self, authorization: ToolAuthorization) -> usize {
        let rows = std::mem::take(&mut self.answered_approval_rows);
        let mut stamped = 0;
        for row_key in rows {
            if let Some(entry) = self.tool_entry_mut_by_key(row_key) {
                entry.authorization = Some(authorization);
                stamped += 1;
            }
        }
        stamped
    }

    /// Record that one call was allowed to run by a standing rule, naming the
    /// call rather than the rows an approval just closed.
    ///
    /// The modal path stamps what [`Self::end_tool_approval_waits`] answered,
    /// because a person was asked and the answer covers those rows. An
    /// automatic grant never opens a wait, so there is nothing to answer and
    /// the fact has to travel with the call itself. Without this the row
    /// renders with no authorisation at all, which is the ambiguity the
    /// marker exists to remove, and it is the common case rather than the
    /// rare one.
    ///
    /// Returns whether a row took the stamp.
    pub fn authorize_tool_call(&mut self, id: &str, authorization: ToolAuthorization) -> bool {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        match self.tool_entry_mut_by_key(row_key) {
            Some(entry) => {
                entry.authorization = Some(authorization);
                true
            }
            None => false,
        }
    }

    /// Set a call's one-line input preview.
    pub fn set_tool_input_preview(&mut self, id: &str, preview: impl Into<String>) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.input_preview = Some(preview.into());
    }

    /// Record the model's stated purpose without replacing the inspectable input.
    pub fn set_tool_purpose(&mut self, id: &str, purpose: impl Into<String>) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.purpose = Some(purpose.into());
    }

    /// Set or correct a call's display name.
    pub fn set_tool_name(&mut self, id: &str, name: impl Into<String>) {
        let name = name.into();
        if name.is_empty() {
            return;
        }
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.name = name;
    }

    /// Set a multi-line detail preview for a tool call.
    pub fn set_tool_detail_preview(&mut self, id: &str, preview: impl Into<String>) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.detail_preview = Some(preview.into());
        entry.detail_preview_evicted = false;
        self.touch_tool_result(row_key);
        self.enforce_tool_result_resident_cap();
    }

    /// Set or replace a bounded output preview for a tool call.
    pub fn set_tool_output_preview(&mut self, id: &str, preview: impl Into<String>) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.output_preview = Some(preview.into());
        entry.output_preview_evicted = false;
        self.touch_tool_result(row_key);
        self.enforce_tool_result_resident_cap();
    }

    /// Retain the full result's extent independently of its bounded preview.
    pub fn set_tool_output_line_count(&mut self, id: &str, lines: usize) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        self.tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call")
            .output_line_count = Some(lines);
    }

    /// Set a row's status and preview by its stable key, for a call whose
    /// outcome arrives after its own update stream closed: a command started
    /// in the background runs on, and a later call reports how it ended.
    pub fn set_tool_row_state(
        &mut self,
        row_key: u64,
        status: ToolStatus,
        preview: Option<String>,
    ) -> bool {
        let now = SystemTime::now();
        let Some(entry) = self.tool_entry_mut_by_key(row_key) else {
            return false;
        };
        entry.status = status;
        if matches!(status, ToolStatus::Pending | ToolStatus::Running) {
            entry.finished_at = None;
        } else {
            entry.finished_at = Some(now);
        }
        if let Some(preview) = preview {
            entry.output_preview = Some(preview);
            entry.output_preview_evicted = false;
            self.touch_tool_result(row_key);
            self.enforce_tool_result_resident_cap();
        }
        true
    }

    /// Drop the row of a call whose result now shows on another row, such as
    /// a `wait_command` whose outcome settled the command it waited for.
    pub fn fold_away_tool_call(&mut self, id: &str) {
        self.remove_tool_call(id);
    }

    /// Attach metadata for a full tool result spooled to disk.
    pub fn set_tool_output_spool(&mut self, id: &str, spool: ToolResultSpool) {
        let row_key = self.ensure_live_row(id, SystemTime::now());
        let entry = self
            .tool_entry_mut_by_key(row_key)
            .expect("row key must point at a tool call");
        entry.output_spool = Some(spool);
    }

    /// Pin or clear an expanded row for a concrete tool row, keyed on the stable
    /// [`ToolCallEntry::row_key`] so it works across turn boundaries.
    pub fn set_tool_expanded(&mut self, row_key: u64, expanded: bool) -> bool {
        let Some(entry) = self.tool_entry_mut_by_key(row_key) else {
            return false;
        };
        entry.expanded = expanded;
        true
    }

    /// Clear every user-pinned expanded tool-call row, returning the number
    /// changed.
    pub fn clear_expanded_tool_calls(&mut self) -> usize {
        let mut cleared = 0;
        for item in &mut self.items {
            let TimelineKind::ToolCall(entry) = &mut item.kind else {
                continue;
            };
            if entry.expanded {
                entry.expanded = false;
                cleared += 1;
            }
        }
        cleared
    }

    /// Pin or clear a persistent inline diff peek for a concrete tool row, keyed
    /// on the stable [`ToolCallEntry::row_key`] so it works across turn
    /// boundaries.
    pub fn set_tool_peeked(&mut self, row_key: u64, peeked: bool) -> bool {
        let Some(entry) = self.tool_entry_mut_by_key(row_key) else {
            return false;
        };
        entry.peeked = peeked;
        true
    }

    /// Clear every user-pinned peeked tool-call diff, returning the number
    /// changed.
    pub fn clear_peeked_tool_calls(&mut self) -> usize {
        let mut cleared = 0;
        for item in &mut self.items {
            let TimelineKind::ToolCall(entry) = &mut item.kind else {
                continue;
            };
            if entry.peeked {
                entry.peeked = false;
                cleared += 1;
            }
        }
        cleared
    }

    /// Finish a tool call with a terminal status and optional output preview.
    pub fn finish_tool_call(
        &mut self,
        id: &str,
        status: ToolStatus,
        output_preview: Option<String>,
    ) {
        if status == ToolStatus::ParseAborted {
            self.remove_tool_call(id);
            return;
        }
        let now = SystemTime::now();
        let row_key = self.ensure_live_row(id, now);
        {
            let entry = self
                .tool_entry_mut_by_key(row_key)
                .expect("row key must point at a tool call");
            entry.status = status;
            // A duration needs an observed start as well as this finish.
            entry.finished_at = Some(now);
        }
        if let Some(preview) = output_preview {
            self.set_tool_output_preview(id, preview);
        }
    }

    /// Replay-created clocks are not measurements of the recorded actions.
    pub fn discard_tool_timings(&mut self) {
        for item in &mut self.items {
            if let TimelineKind::ToolCall(entry) = &mut item.kind {
                entry.started_at = None;
                entry.finished_at = None;
            }
        }
    }

    /// Drop every timeline item. Counters stay monotonic for the app lifetime.
    pub fn clear(&mut self) {
        self.items.clear();
        self.tool_rows.clear();
        self.live_tool_ids.clear();
        self.streaming_visible_text.clear();
        self.turn_text_open = false;
        self.turn_closed_text.clear();
        self.open_call = None;
        self.tool_result_resident_bytes = 0;
        self.tool_result_lru.clear();
        self.tool_result_evictions = 0;
    }

    fn append_message_at(
        &mut self,
        role: MessageRole,
        text: impl Into<String>,
        ts: SystemTime,
    ) -> String {
        let id = self.mint_message_id();
        let message = Message::new(id.clone(), role, text);
        self.push_kind_at(TimelineKind::Message(message), ts);
        id
    }

    fn begin_streaming_at(&mut self, ts: SystemTime) -> String {
        if !self.is_streaming() && !self.turn_text_open {
            self.streaming_visible_text.clear();
            self.turn_closed_text.clear();
        }
        self.turn_text_open = true;
        let index = self.open_segment(ts);
        match &self.items[index].kind {
            TimelineKind::Message(message) => message.id.clone(),
            _ => unreachable!("streaming index must point at a message"),
        }
    }

    /// The segment new text goes to: the streaming segment at the bottom, or a
    /// new one. A streaming segment that a tool row or a notice has since
    /// followed is closed first, so its text joins the turn's closed prefix.
    fn open_segment(&mut self, ts: SystemTime) -> usize {
        if let Some(index) = self.latest_streaming_assistant_segment() {
            return index;
        }
        if self.is_streaming() {
            self.close_streaming_segment();
        }
        self.turn_text_open = true;
        self.ensure_streaming_assistant_segment(ts)
    }

    fn replace_open_text(&mut self, text: &str, ts: SystemTime) {
        let index = self.open_segment(ts);
        let TimelineKind::Message(message) = &mut self.items[index].kind else {
            unreachable!("streaming index must point at a message");
        };
        message.text = text.to_string();
        self.streaming_visible_text = format!("{}{}", self.turn_closed_text, text);
    }

    fn push_delta_at(&mut self, delta: &str, ts: SystemTime) -> bool {
        if delta.is_empty() {
            return false;
        }
        let index = self.open_segment(ts);
        let TimelineKind::Message(message) = &mut self.items[index].kind else {
            unreachable!("streaming index must point at a message");
        };
        message.text.push_str(delta);
        let text = message.text.clone();
        self.streaming_visible_text = format!("{}{}", self.turn_closed_text, text);
        true
    }

    fn set_call_text_at(&mut self, call_id: Option<&str>, text: &str, ts: SystemTime) -> bool {
        if let Some(call_id) = call_id {
            if self
                .open_call
                .as_deref()
                .is_some_and(|open| open != call_id)
            {
                self.close_streaming_segment();
            }
        }
        self.replace_open_text(text, ts);
        if let Some(call_id) = call_id {
            self.open_call = Some(call_id.to_string());
        }
        true
    }

    /// Adopt Harn's turn text. It may be the whole turn so far (earlier calls'
    /// text first) or only the current call's; the closed segments' prefix is
    /// stripped when present, and what remains is the open segment's text.
    fn set_streaming_text_at(&mut self, text: &str, ts: SystemTime) -> bool {
        // Open first: a segment a tool row has since followed is closed here,
        // and its text must be in the prefix before the prefix is stripped.
        self.open_segment(ts);
        let call_text = text
            .strip_prefix(self.turn_closed_text.as_str())
            .unwrap_or(text)
            .to_string();
        self.replace_open_text(&call_text, ts);
        true
    }

    fn push_notice_at(&mut self, text: impl Into<String>, level: NoticeLevel, ts: SystemTime) {
        self.push_kind_at(
            TimelineKind::Notice(Notice {
                text: text.into(),
                level,
                code: None,
            }),
            ts,
        );
    }

    pub fn push_advisory(&mut self, advisory: RuntimeAdvisory) {
        self.push_kind_at(TimelineKind::Advisory(advisory), SystemTime::now());
    }

    /// Push an info notice that carries the emitting diagnostic's code.
    ///
    /// Each notice stays its own timeline item — transcript search and the
    /// persisted conversation still see every line. Only the transcript
    /// renderer folds a consecutive run of one code into a summary row.
    pub fn push_coded_notice(&mut self, text: impl Into<String>, code: impl Into<String>) {
        self.push_kind_at(
            TimelineKind::Notice(Notice {
                text: text.into(),
                level: NoticeLevel::Info,
                code: Some(code.into()),
            }),
            SystemTime::now(),
        );
    }

    fn begin_tool_call_at(&mut self, id: &str, name: &str, ts: SystemTime) {
        match self.live_tool_ids.get(id).copied() {
            Some(row_key) => {
                let entry = self
                    .tool_entry_mut_by_key(row_key)
                    .expect("row key must point at a tool call");
                if entry.name.is_empty() || entry.name == id {
                    entry.name = name.to_string();
                }
                if entry.status == ToolStatus::Pending {
                    entry.status = ToolStatus::Running;
                }
                // First observable start wins, so a duplicate begin envelope
                // doesn't restart the per-action clock.
                entry.started_at.get_or_insert(ts);
            }
            None => {
                let row_key = self.mint_tool_row_key();
                let mut entry = ToolCallEntry::new(row_key, id, name, ToolStatus::Running);
                entry.started_at = Some(ts);
                let index = self.push_kind_at(TimelineKind::ToolCall(Box::new(entry)), ts);
                self.tool_rows.insert(row_key, index);
                self.live_tool_ids.insert(id.to_string(), row_key);
            }
        }
    }

    fn ensure_streaming_assistant_segment(&mut self, ts: SystemTime) -> usize {
        if let Some(index) = self.latest_streaming_assistant_segment() {
            return index;
        }
        let id = self.mint_message_id();
        let message = Message {
            id,
            role: MessageRole::Assistant,
            text: String::new(),
            streaming: true,
            draft_state: DraftState::Settled,
            turn_duration_ms: None,
        };
        self.push_kind_at(TimelineKind::Message(message), ts)
    }

    fn latest_streaming_assistant_segment(&self) -> Option<usize> {
        let last = self.items.len().checked_sub(1)?;
        match &self.items[last].kind {
            TimelineKind::Message(message)
                if message.role == MessageRole::Assistant && message.streaming =>
            {
                Some(last)
            }
            _ => None,
        }
    }

    /// Resolve the CURRENT turn's row for harn `id`, creating a fresh
    /// `Pending` placeholder row (with a new stable `row_key`) when the id has
    /// not been seen this turn — e.g. a status update that races ahead of the
    /// begin envelope. Returns the row's stable `row_key`.
    fn ensure_live_row(&mut self, id: &str, ts: SystemTime) -> u64 {
        if let Some(row_key) = self.live_tool_ids.get(id).copied() {
            return row_key;
        }
        let row_key = self.mint_tool_row_key();
        let entry = ToolCallEntry::new(row_key, id, id, ToolStatus::Pending);
        let index = self.push_kind_at(TimelineKind::ToolCall(Box::new(entry)), ts);
        self.tool_rows.insert(row_key, index);
        self.live_tool_ids.insert(id.to_string(), row_key);
        row_key
    }

    fn tool_entry_by_key(&self, row_key: u64) -> Option<&ToolCallEntry> {
        let index = *self.tool_rows.get(&row_key)?;
        match &self.items.get(index)?.kind {
            TimelineKind::ToolCall(entry) => Some(entry),
            _ => None,
        }
    }

    fn tool_entry_mut_by_key(&mut self, row_key: u64) -> Option<&mut ToolCallEntry> {
        let index = *self.tool_rows.get(&row_key)?;
        match &mut self.items.get_mut(index)?.kind {
            TimelineKind::ToolCall(entry) => Some(entry),
            _ => None,
        }
    }

    /// Drop the row of a call the runtime announced and then never dispatched.
    ///
    /// Such a call has no outcome to show: it did not run, and if the model
    /// still wants it, it proposes it again as a new call with its own row.
    pub fn discard_undispatched_tool_call(&mut self, id: &str) {
        self.remove_tool_call(id);
    }

    fn remove_tool_call(&mut self, id: &str) {
        let Some(row_key) = self.live_tool_ids.remove(id) else {
            return;
        };
        let Some(index) = self.tool_rows.remove(&row_key) else {
            return;
        };
        self.items.remove(index);
        self.rebuild_tool_rows();
        self.tool_result_lru
            .retain(|candidate| *candidate != row_key);
        self.recompute_tool_result_resident_bytes();
    }

    /// Recompute `row_key -> index` after a removal shifts `items`. The stable
    /// `row_key` values and the per-turn id map are unchanged.
    fn rebuild_tool_rows(&mut self) {
        self.tool_rows.clear();
        for (index, item) in self.items.iter().enumerate() {
            if let TimelineKind::ToolCall(entry) = &item.kind {
                self.tool_rows.insert(entry.row_key, index);
            }
        }
    }

    fn mint_tool_row_key(&mut self) -> u64 {
        let row_key = self.next_tool_row_key;
        self.next_tool_row_key += 1;
        row_key
    }

    fn mint_message_id(&mut self) -> String {
        self.next_message_id += 1;
        format!("msg-{}", self.next_message_id)
    }

    fn push_kind_at(&mut self, kind: TimelineKind, ts: SystemTime) -> usize {
        self.next_seq += 1;
        self.items.push(TimelineItem {
            seq: self.next_seq,
            ts,
            kind,
        });
        self.items.len() - 1
    }

    fn touch_tool_result(&mut self, row_key: u64) {
        self.tool_result_lru
            .retain(|candidate| *candidate != row_key);
        self.tool_result_lru.push_back(row_key);
    }

    fn enforce_tool_result_resident_cap(&mut self) {
        self.recompute_tool_result_resident_bytes();
        while self.tool_result_resident_bytes > self.tool_result_resident_cap_bytes {
            let Some(row_key) = self.tool_result_lru.pop_front() else {
                break;
            };
            if self.evict_tool_result_previews(row_key) {
                self.tool_result_evictions += 1;
                self.recompute_tool_result_resident_bytes();
            }
        }
    }

    fn evict_tool_result_previews(&mut self, row_key: u64) -> bool {
        let Some(entry) = self.tool_entry_mut_by_key(row_key) else {
            return false;
        };
        let mut evicted = false;
        if entry.output_preview.take().is_some() {
            entry.output_preview_evicted = true;
            evicted = true;
        }
        if entry.detail_preview.take().is_some() {
            entry.detail_preview_evicted = true;
            evicted = true;
        }
        evicted
    }

    fn recompute_tool_result_resident_bytes(&mut self) {
        self.tool_result_resident_bytes = self
            .tool_calls()
            .map(|entry| {
                entry.output_preview.as_ref().map_or(0, String::len)
                    + entry.detail_preview.as_ref().map_or(0, String::len)
            })
            .sum();
    }
}

impl<'a> IntoIterator for &'a TimelineStore {
    type Item = &'a TimelineItem;
    type IntoIter = std::slice::Iter<'a, TimelineItem>;

    fn into_iter(self) -> Self::IntoIter {
        self.items.iter()
    }
}

fn tool_result_cap_bytes_from_env() -> usize {
    match std::env::var(TOOL_RESULT_CAP_ENV)
        .ok()
        .and_then(|value| value.trim().parse::<usize>().ok())
    {
        Some(value) => value,
        None => DEFAULT_TOOL_RESULT_CAP_BYTES,
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, UNIX_EPOCH};

    use super::*;

    fn item_labels(store: &TimelineStore) -> Vec<String> {
        store
            .iter()
            .map(|item| match &item.kind {
                TimelineKind::Message(message) => {
                    format!("{:?}:{}", message.role, message.text)
                }
                TimelineKind::ToolCall(entry) => format!("tool:{}", entry.name),
                TimelineKind::Notice(notice) => format!("notice:{}", notice.text),
                TimelineKind::Advisory(advisory) => format!("advisory:{}", advisory.body),
                TimelineKind::PurposeLabel(label) => format!("purpose:{}", label.text),
            })
            .collect()
    }

    #[test]
    fn missing_or_replayed_timing_is_unknown_instead_of_a_measured_zero() {
        let mut store = TimelineStore::new();
        store.finish_tool_call("missing-start", ToolStatus::Ok, None);
        let row = store.tool_call("missing-start").unwrap().row_key;
        assert_eq!(store.tool_call("missing-start").unwrap().duration(), None);
        store.set_tool_row_state(row, ToolStatus::Interrupted, None);
        assert_eq!(store.tool_call("missing-start").unwrap().duration(), None);
        store.begin_tool_call("observed", "run");
        store.update_tool_status("observed", ToolStatus::Running);
        store.finish_tool_call("observed", ToolStatus::Ok, None);
        assert!(store.tool_call("observed").unwrap().duration().is_some());
        store.discard_tool_timings();
        assert!(store.tool_calls().all(|entry| entry.duration().is_none()));
    }

    #[test]
    fn sequence_order_ignores_out_of_order_timestamps() {
        let mut store = TimelineStore::new();
        let late = UNIX_EPOCH + Duration::from_secs(30);
        let early = UNIX_EPOCH + Duration::from_secs(10);

        store.push_delta_at("assistant", late);
        store.begin_tool_call_at("t1", "run", early);
        store.push_notice_at("Model selected: local.", NoticeLevel::Info, early);

        let seqs: Vec<u64> = store.iter().map(|item| item.seq).collect();
        assert_eq!(seqs, vec![1, 2, 3]);
        assert_eq!(
            item_labels(&store),
            vec![
                "Assistant:assistant",
                "tool:run",
                "notice:Model selected: local."
            ]
        );
        assert!(store.items()[0].ts > store.items()[1].ts);
    }

    #[test]
    fn approval_wait_is_folded_out_of_the_row_duration_in_wire_order() {
        // Harn's real order (trace: dogfood 2026-09-01, call_33gUsj...): tool_call
        // pending -> in_progress -> [permission card, ~94s] -> completed. The
        // card is closed without the tool-call id, as the app does.
        let mut store = TimelineStore::new();
        let t0 = UNIX_EPOCH + Duration::from_secs(100);
        store.begin_tool_call_at("call_1", "run", t0);
        store.begin_tool_approval_wait_at("call_1", t0 + Duration::from_millis(10));
        // An unrelated finished row must not be touched by the close.
        store.begin_tool_call_at("call_0", "read", t0);
        assert_eq!(
            store.end_tool_approval_waits_at(t0 + Duration::from_secs(94)),
            1
        );
        store.finish_tool_call("call_1", ToolStatus::Ok, None);

        let entry = store.tool_call("call_1").expect("row exists");
        assert_eq!(entry.approval_wait, Duration::from_millis(93_990));
        assert!(entry.approval_wait_started_at.is_none());
        let shown = entry.duration().expect("finished");
        // finish_tool_call stamps `now`, which is far past t0 on a real clock,
        // so assert the subtraction happened rather than an absolute value.
        let wall = entry
            .finished_at
            .unwrap()
            .duration_since(entry.started_at.unwrap())
            .unwrap();
        assert_eq!(shown, wall.saturating_sub(Duration::from_millis(93_990)));
        assert_eq!(store.end_tool_approval_waits_at(t0), 0);
    }

    #[test]
    fn assistant_stream_splits_around_interleaved_events() {
        let mut store = TimelineStore::new();
        let ts = UNIX_EPOCH;

        store.set_streaming_text_at("first", ts);
        store.begin_tool_call_at("t1", "read", ts);
        store.push_notice_at("Model selected: local.", NoticeLevel::Info, ts);
        store.set_streaming_text_at("first second", ts);

        assert_eq!(
            item_labels(&store),
            vec![
                "Assistant:first",
                "tool:read",
                "notice:Model selected: local.",
                "Assistant: second"
            ]
        );
    }

    #[test]
    fn assistant_stream_can_retract_a_visible_suffix() {
        let mut store = TimelineStore::new();
        let ts = UNIX_EPOCH;

        store.set_streaming_text_at("answer {\"verdict\"", ts);
        store.set_streaming_text_at("answer", ts);

        assert_eq!(store.streaming_visible_text(), "answer");
        assert_eq!(item_labels(&store), vec!["Assistant:answer"]);
    }

    #[test]
    fn tool_update_before_begin_keeps_first_observed_position() {
        let mut store = TimelineStore::new();
        store.append_message(MessageRole::User, "hi");
        store.update_tool_status("t1", ToolStatus::Running);
        store.append_message(MessageRole::Assistant, "working");
        store.begin_tool_call("t1", "edit");

        assert_eq!(
            item_labels(&store),
            vec!["User:hi", "tool:edit", "Assistant:working"]
        );
    }

    #[test]
    fn message_count_before_tool_call_targets_transcript_prefix() {
        let mut store = TimelineStore::new();
        store.append_message(MessageRole::User, "first");
        store.append_message(MessageRole::Assistant, "answer");
        store.begin_tool_call("t1", "read");
        store.append_message(MessageRole::User, "second");
        store.begin_tool_call("t2", "edit");

        let t1 = store.tool_call("t1").unwrap().row_key;
        let t2 = store.tool_call("t2").unwrap().row_key;
        assert_eq!(store.message_count_before_tool_call(t1), Some(2));
        assert_eq!(store.message_count_before_tool_call(t2), Some(3));
        assert_eq!(store.message_count_before_tool_call(u64::MAX), None);
    }

    #[test]
    fn tool_begin_does_not_regress_terminal_status() {
        let mut store = TimelineStore::new();
        store.finish_tool_call("t1", ToolStatus::Ok, Some("done".into()));
        store.begin_tool_call("t1", "read");

        let entry = store.tool_call("t1").unwrap();
        assert_eq!(entry.name, "read");
        assert_eq!(entry.status, ToolStatus::Ok);
        assert_eq!(entry.output_preview.as_deref(), Some("done"));
    }

    #[test]
    fn reused_tool_id_in_a_new_turn_creates_a_distinct_row() {
        // Harn restarts tool-call ids per turn, so `tc_1` recurs. A new turn's
        // updates must land on a NEW row and never mutate the previous turn's
        // finished row (the cross-turn row-collision defect).
        let mut store = TimelineStore::new();

        // Turn 1: tc_1 runs and completes.
        store.begin_turn();
        store.begin_tool_call("tc_1", "read");
        store.finish_tool_call("tc_1", ToolStatus::Ok, Some("turn 1 output".into()));
        let turn1_key = store.tool_call("tc_1").unwrap().row_key;

        // Turn 2: harn reuses tc_1 for a different call that gets blocked.
        store.begin_turn();
        store.begin_tool_call("tc_1", "run");
        store.update_tool_status("tc_1", ToolStatus::Error);
        store.set_tool_output_preview("tc_1", "blocked");
        let turn2_key = store.tool_call("tc_1").unwrap().row_key;

        // Two distinct rows exist, each with its own identity.
        assert_ne!(turn1_key, turn2_key);
        let rows: Vec<(&str, ToolStatus)> = store
            .tool_calls()
            .map(|entry| (entry.name.as_str(), entry.status))
            .collect();
        assert_eq!(
            rows,
            vec![("read", ToolStatus::Ok), ("run", ToolStatus::Error)]
        );

        // Turn 1's row is untouched by turn 2's updates.
        let turn1 = store.tool_call_by_row_key(turn1_key).unwrap();
        assert_eq!(turn1.name, "read");
        assert_eq!(turn1.status, ToolStatus::Ok);
        assert_eq!(turn1.output_preview.as_deref(), Some("turn 1 output"));

        // The live id resolves to turn 2's row.
        let turn2 = store.tool_call("tc_1").unwrap();
        assert_eq!(turn2.name, "run");
        assert_eq!(turn2.status, ToolStatus::Error);
        assert_eq!(turn2.output_preview.as_deref(), Some("blocked"));
    }

    #[test]
    fn parse_aborted_tool_call_is_removed() {
        let mut store = TimelineStore::new();
        store.begin_tool_call("t1", "read");
        store.finish_tool_call("t1", ToolStatus::ParseAborted, None);

        assert!(store.tool_call("t1").is_none());
        assert!(store.is_empty());
    }

    #[test]
    fn tool_output_spool_attaches_to_placeholder() {
        let mut store = TimelineStore::new();
        store.set_tool_output_spool(
            "t1",
            ToolResultSpool {
                path: ".burin/tool-results/t1.txt".into(),
                byte_len: 12,
                line_count: 2,
            },
        );

        let entry = store.tool_call("t1").expect("placeholder");
        assert_eq!(entry.id, "t1");
        assert_eq!(entry.output_spool.as_ref().unwrap().byte_len, 12);
        assert_eq!(entry.output_spool.as_ref().unwrap().line_count, 2);
    }

    /// The falsifier for "…to finish:The command has completed…": two model
    /// calls in one turn with only a folded tool call between them. The
    /// cumulative text keeps growing across calls, but each call gets its own
    /// segment and only the live one is streaming (so only it has a caret).
    #[test]
    fn each_model_call_writes_its_own_segment_of_the_cumulative_text() {
        let mut store = TimelineStore::new();
        store.append_message(MessageRole::User, "run it and wait");
        store.begin_streaming();
        store.set_streaming_text("Now I'll wait for the command to finish:");
        assert!(store.close_streaming_segment());
        store.set_streaming_text(
            "Now I'll wait for the command to finish:The last line was step 6.",
        );
        let texts: Vec<(String, bool)> = store
            .iter()
            .filter_map(|item| match &item.kind {
                TimelineKind::Message(m) if m.role == MessageRole::Assistant => {
                    Some((m.text.clone(), m.streaming))
                }
                _ => None,
            })
            .collect();
        assert_eq!(
            texts,
            vec![
                (
                    "Now I'll wait for the command to finish:".to_string(),
                    false
                ),
                ("The last line was step 6.".to_string(), true),
            ]
        );
        // The end of the turn still closes everything and resets the text.
        store.finish_streaming();
        assert!(!store.is_streaming());
        assert!(store.streaming_visible_text().is_empty());
    }

    #[test]
    fn tool_output_preview_update_respects_resident_cap() {
        let mut store = TimelineStore::with_tool_result_resident_cap_bytes(8);
        store.set_tool_output_preview("t1", "1234");
        store.set_tool_output_preview("t2", "abcdef");

        assert!(store.tool_result_resident_bytes() <= store.tool_result_resident_cap_bytes());
        assert_eq!(store.tool_result_evictions(), 1);
        assert!(store.tool_call("t1").unwrap().output_preview.is_none());
        assert!(store.tool_call("t1").unwrap().output_preview_evicted);
        assert_eq!(
            store.tool_call("t2").unwrap().output_preview.as_deref(),
            Some("abcdef")
        );
    }

    #[test]
    fn tool_expanded_state_pins_and_clears_rows() {
        let mut store = TimelineStore::new();
        store.finish_tool_call("t1", ToolStatus::Ok, Some("done".into()));
        store.finish_tool_call("t2", ToolStatus::Ok, Some("done too".into()));

        let t1 = store.tool_call("t1").unwrap().row_key;
        assert!(store.set_tool_expanded(t1, true));
        assert!(store.tool_call("t1").unwrap().expanded);
        assert!(!store.tool_call("t2").unwrap().expanded);
        assert!(!store.set_tool_expanded(u64::MAX, true));

        assert_eq!(store.clear_expanded_tool_calls(), 1);
        assert!(!store.tool_call("t1").unwrap().expanded);
        assert_eq!(store.clear_expanded_tool_calls(), 0);
    }

    #[test]
    fn tool_peeked_state_pins_and_clears_rows_independently_of_expanded() {
        let mut store = TimelineStore::new();
        store.finish_tool_call("t1", ToolStatus::Ok, Some("done".into()));
        store.finish_tool_call("t2", ToolStatus::Ok, Some("done too".into()));

        let t1 = store.tool_call("t1").unwrap().row_key;
        assert!(store.set_tool_peeked(t1, true));
        assert!(store.tool_call("t1").unwrap().peeked);
        assert!(!store.tool_call("t1").unwrap().expanded);
        assert!(!store.tool_call("t2").unwrap().peeked);
        assert!(!store.set_tool_peeked(u64::MAX, true));

        // Peek state persists across an unrelated lifecycle update (re-render).
        store.finish_tool_call("t3", ToolStatus::Ok, Some("later".into()));
        assert!(store.tool_call("t1").unwrap().peeked);

        assert_eq!(store.clear_peeked_tool_calls(), 1);
        assert!(!store.tool_call("t1").unwrap().peeked);
        assert_eq!(store.clear_peeked_tool_calls(), 0);
    }

    #[test]
    fn tool_result_resident_cap_evicts_lru_previews() {
        let mut store = TimelineStore::with_tool_result_resident_cap_bytes(12);

        store.finish_tool_call("t1", ToolStatus::Ok, Some("1234567890".into()));
        store.finish_tool_call("t2", ToolStatus::Ok, Some("abcdef".into()));

        assert!(store.tool_result_resident_bytes() <= store.tool_result_resident_cap_bytes());
        assert_eq!(store.tool_result_evictions(), 1);
        let evicted = store.tool_call("t1").unwrap();
        assert!(evicted.output_preview.is_none());
        assert!(evicted.output_preview_evicted);
        let resident = store.tool_call("t2").unwrap();
        assert_eq!(resident.output_preview.as_deref(), Some("abcdef"));
        assert!(!resident.output_preview_evicted);
    }

    #[test]
    fn tool_result_lru_touch_keeps_recent_preview() {
        let mut store = TimelineStore::with_tool_result_resident_cap_bytes(12);

        store.finish_tool_call("t1", ToolStatus::Ok, Some("aaaa".into()));
        store.finish_tool_call("t2", ToolStatus::Ok, Some("bbbb".into()));
        store.finish_tool_call("t1", ToolStatus::Ok, Some("aaaaaa".into()));
        store.finish_tool_call("t3", ToolStatus::Ok, Some("cccccc".into()));

        assert!(store.tool_result_resident_bytes() <= store.tool_result_resident_cap_bytes());
        assert_eq!(
            store.tool_call("t1").unwrap().output_preview.as_deref(),
            Some("aaaaaa")
        );
        assert!(store.tool_call("t2").unwrap().output_preview.is_none());
        assert_eq!(
            store.tool_call("t3").unwrap().output_preview.as_deref(),
            Some("cccccc")
        );
    }

    #[test]
    fn zero_tool_result_resident_cap_keeps_row_and_spool() {
        let mut store = TimelineStore::with_tool_result_resident_cap_bytes(0);

        store.finish_tool_call("t1", ToolStatus::Ok, Some("large output".into()));
        store.set_tool_output_spool(
            "t1",
            ToolResultSpool {
                path: ".burin/tool-results/t1.txt".into(),
                byte_len: 11,
                line_count: 1,
            },
        );

        assert_eq!(store.tool_result_resident_bytes(), 0);
        let entry = store.tool_call("t1").expect("tool row should remain");
        assert!(entry.output_preview.is_none());
        assert!(entry.output_preview_evicted);
        assert_eq!(
            entry.output_spool.as_ref().map(|spool| spool.path.as_str()),
            Some(".burin/tool-results/t1.txt")
        );
    }

    #[test]
    fn clear_resets_tool_result_cache_metrics() {
        let mut store = TimelineStore::with_tool_result_resident_cap_bytes(0);
        store.finish_tool_call("t1", ToolStatus::Ok, Some("large output".into()));

        store.clear();

        assert_eq!(store.tool_result_resident_bytes(), 0);
        assert_eq!(store.tool_result_evictions(), 0);
    }

    #[test]
    fn clear_keeps_ids_monotonic() {
        let mut store = TimelineStore::new();
        assert_eq!(store.append_message(MessageRole::User, "one"), "msg-1");
        store.clear();
        assert_eq!(store.append_message(MessageRole::User, "two"), "msg-2");
        assert_eq!(store.items()[0].seq, 2);
    }
}
