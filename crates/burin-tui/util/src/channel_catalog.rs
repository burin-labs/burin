//! Channel receipt discovery for canonical Harn sessions.
//!
//! The interactive TUI and the headless `burin channels` command both consume
//! the same typed session-store events. This module folds `channel_emit` and
//! `channel_match` receipts into a per-channel summary so the two surfaces
//! cannot drift.

use std::collections::{BTreeSet, HashMap};

use anyhow::{Context, Result};
use futures::executor::block_on;
use harn_session_store::{ReadRange, SessionEventKind, SessionStore, StoredEvent, MAX_READ_BATCH};
use serde_json::{json, Map, Value};

use crate::session_catalog::{
    canonical_session_store_path, load_project_sessions, open_canonical_store, MAX_SESSION_LIMIT,
};
use crate::timestamp::iso_from_millis;

pub const DEFAULT_LIMIT: i64 = 20;
pub const MAX_LIMIT: i64 = 200;

#[derive(Debug, Clone, PartialEq)]
pub struct ChannelCatalog {
    pub project_root: String,
    pub session_id: String,
    pub channels: Vec<ChannelSummary>,
    pub events: Vec<ChannelEvent>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ChannelEvent {
    pub id: String,
    pub kind: &'static str,
    pub channel: String,
    pub event_id: String,
    pub actor: String,
    pub created_at: i64,
    pub scope_label: String,
    pub payload_preview: Option<String>,
    pub batch_label: Option<String>,
    pub trigger_id: Option<String>,
    pub binding_key: Option<String>,
    pub matched_session_id: Option<String>,
    pub raw: Value,
}

impl ChannelEvent {
    pub fn payload(&self) -> Value {
        let mut map = Map::new();
        map.insert("id".into(), json!(self.id));
        map.insert("kind".into(), json!(self.kind));
        map.insert("channel".into(), json!(self.channel));
        map.insert("eventId".into(), json!(self.event_id));
        map.insert("actor".into(), json!(self.actor));
        map.insert("createdAt".into(), json!(self.created_at));
        map.insert("scopeLabel".into(), json!(self.scope_label));
        if let Some(preview) = &self.payload_preview {
            map.insert("payloadPreview".into(), json!(preview));
        }
        if let Some(batch) = &self.batch_label {
            map.insert("batchLabel".into(), json!(batch));
        }
        if let Some(trigger) = &self.trigger_id {
            map.insert("triggerId".into(), json!(trigger));
        }
        if let Some(binding) = &self.binding_key {
            map.insert("bindingKey".into(), json!(binding));
        }
        if let Some(session_id) = &self.matched_session_id {
            map.insert("matchedSessionId".into(), json!(session_id));
        }
        map.insert("raw".into(), self.raw.clone());
        Value::Object(map)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ChannelSummary {
    pub channel: String,
    pub emits: u64,
    pub matches: u64,
    pub fanout: f64,
    pub subscribers: Vec<String>,
    pub batches: Vec<ChannelEvent>,
    pub last_event_at: i64,
    pub recent: Vec<ChannelEvent>,
}

impl ChannelSummary {
    pub fn payload(&self) -> Value {
        json!({
            "channel": self.channel,
            "emits": self.emits,
            "matches": self.matches,
            "fanout": self.fanout,
            "subscribers": self.subscribers,
            "batches": self.batches.iter().map(ChannelEvent::payload).collect::<Vec<_>>(),
            "lastEventAt": self.last_event_at,
            "recent": self.recent.iter().map(ChannelEvent::payload).collect::<Vec<_>>(),
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ChannelMatchRecord {
    Event(Box<ChannelEvent>),
    Summary(ChannelSummary),
}

impl ChannelMatchRecord {
    pub fn payload(&self) -> Value {
        match self {
            ChannelMatchRecord::Event(event) => event.payload(),
            ChannelMatchRecord::Summary(summary) => summary.payload(),
        }
    }
}

struct ChannelSessionData {
    id: String,
    events: Vec<ChannelEvent>,
}

pub fn bounded_limit(limit: i64) -> i64 {
    limit.clamp(1, MAX_LIMIT)
}

pub fn load_channel_catalog(
    project_root: &str,
    session_id: Option<&str>,
    limit: i64,
) -> Result<Option<ChannelCatalog>> {
    let Some(session) = load_channel_session(project_root, session_id)? else {
        return Ok(None);
    };
    let (channels, events) = channel_snapshot_from_messages(&session.events, limit);
    Ok(Some(ChannelCatalog {
        project_root: project_root.to_string(),
        session_id: session.id,
        channels,
        events,
    }))
}

pub fn find_channel_record(
    catalog: &ChannelCatalog,
    handle: Option<&str>,
) -> Option<ChannelMatchRecord> {
    let trimmed = handle?.trim();
    if trimmed.is_empty() {
        return None;
    }
    let exact = catalog
        .events
        .iter()
        .find(|event| event.id == trimmed || event.event_id == trimmed);
    let event = exact.or_else(|| {
        catalog
            .events
            .iter()
            .find(|event| event.id.starts_with(trimmed) || event.event_id.starts_with(trimmed))
    });
    if let Some(event) = event {
        return Some(ChannelMatchRecord::Event(Box::new(event.clone())));
    }
    catalog
        .channels
        .iter()
        .find(|summary| summary.channel == trimmed)
        .cloned()
        .map(ChannelMatchRecord::Summary)
}

pub fn format_channels_table(channels: &[ChannelSummary]) -> String {
    if channels.is_empty() {
        return "No channel receipts observed.".to_string();
    }
    let mut lines = vec!["CHANNEL EMITS MATCHES FANOUT SUBSCRIBERS LAST".to_string()];
    for channel in channels {
        let cols = [
            pad_end(&truncate(&channel.channel, 32), 32),
            pad_start(&channel.emits.to_string(), 5),
            pad_start(&channel.matches.to_string(), 7),
            pad_start(&format_fanout(channel.fanout), 6),
            pad_end(&truncate(&channel.subscribers.join(","), 24), 24),
            format_age(channel.last_event_at),
        ];
        lines.push(cols.join(" "));
    }
    lines.join("\n")
}

pub fn format_channel_inspect(record: &ChannelMatchRecord) -> String {
    match record {
        ChannelMatchRecord::Summary(summary) => {
            let mut lines = vec![
                format!("channel {}", summary.channel),
                format!(
                    "emits {}, matches {}, fanout {}",
                    summary.emits,
                    summary.matches,
                    format_fanout(summary.fanout)
                ),
                format!(
                    "subscribers {}",
                    if summary.subscribers.is_empty() {
                        "-".to_string()
                    } else {
                        summary.subscribers.join(", ")
                    }
                ),
            ];
            for event in summary.recent.iter().rev() {
                lines.push(format!(
                    "- {} {}, {}, {}",
                    event.kind,
                    event.event_id,
                    event.actor,
                    format_age(event.created_at)
                ));
                if let Some(preview) = &event.payload_preview {
                    lines.push(format!("  payload: {preview}"));
                }
                if let Some(batch) = &event.batch_label {
                    lines.push(format!("  {batch}"));
                }
            }
            lines.join("\n")
        }
        ChannelMatchRecord::Event(event) => {
            let mut details = vec![
                format!("{} {}", event.kind, event.event_id),
                format!("channel {}", event.channel),
                format!("actor {}", event.actor),
                format!("scope {}", event.scope_label),
                format!(
                    "observed {} ({} ago)",
                    iso_from_millis(event.created_at),
                    format_age(event.created_at)
                ),
            ];
            if let Some(trigger) = &event.trigger_id {
                details.push(format!("trigger {trigger}"));
            }
            if let Some(binding) = &event.binding_key {
                details.push(format!("binding {binding}"));
            }
            if let Some(matched) = &event.matched_session_id {
                details.push(format!("matched session {matched}"));
            }
            if let Some(preview) = &event.payload_preview {
                details.push(format!("payload {preview}"));
            }
            if let Some(batch) = &event.batch_label {
                details.push(batch.clone());
            }
            details.join("\n")
        }
    }
}

fn load_channel_session(
    project_root: &str,
    session_id: Option<&str>,
) -> Result<Option<ChannelSessionData>> {
    let catalog = load_project_sessions(project_root, MAX_SESSION_LIMIT)?;
    let selected = match session_id {
        None => catalog.entries.first(),
        Some(target) => catalog
            .entries
            .iter()
            .find(|entry| entry.id == target || entry.short_id == target)
            .or_else(|| {
                let mut matches = catalog.entries.iter().filter(|entry| {
                    entry.id.starts_with(target) || entry.short_id.starts_with(target)
                });
                let first = matches.next()?;
                matches.next().is_none().then_some(first)
            }),
    };
    let Some(selected) = selected else {
        return Ok(None);
    };
    let store = open_canonical_store(canonical_session_store_path(project_root))
        .context("open canonical Harn session store")?;
    let mut from_event_id = None;
    let mut stored = Vec::new();
    loop {
        let page = block_on(store.read(
            &selected.id,
            ReadRange {
                from_event_id,
                limit: Some(MAX_READ_BATCH),
                ..ReadRange::default()
            },
        ))
        .context("read canonical Harn session events")?;
        stored.extend(page.events);
        let Some(next) = page.next_cursor else {
            break;
        };
        from_event_id = Some(next);
    }
    Ok(Some(channel_session_from_events(&selected.id, &stored)))
}

fn channel_session_from_events(id: &str, stored: &[StoredEvent]) -> ChannelSessionData {
    let mut events = stored
        .iter()
        .filter_map(channel_event_from_stored)
        .collect::<Vec<_>>();
    events.sort_by_key(|event| event.created_at);
    ChannelSessionData {
        id: id.to_string(),
        events,
    }
}

fn channel_event_from_stored(event: &StoredEvent) -> Option<ChannelEvent> {
    let transcript = event
        .payload
        .get("transcript_event")
        .unwrap_or(&event.payload);
    let kind = match &event.kind {
        SessionEventKind::Custom { custom_type } => Some(custom_type.as_str()),
        _ => transcript
            .get("transcriptKind")
            .or_else(|| transcript.get("kind"))
            .and_then(Value::as_str),
    };
    match kind {
        Some("channel_emit")
        | Some("channel_emit_receipt")
        | Some("harn.channel_emit_receipt.v1") => {
            let receipt = transcript
                .get("channelEmit")
                .or_else(|| transcript.get("receipt"))
                .or_else(|| transcript.get("emit"))
                .unwrap_or(transcript);
            event_from_emit(receipt, event.ts_ms)
        }
        Some("channel_match")
        | Some("channel_match_receipt")
        | Some("harn.channel_match_receipt.v1") => {
            let receipt = transcript
                .get("channelMatch")
                .or_else(|| transcript.get("receipt"))
                .or_else(|| transcript.get("match"))
                .unwrap_or(transcript);
            event_from_match(receipt, event.ts_ms)
        }
        _ => None,
    }
}

fn channel_snapshot_from_messages(
    events: &[ChannelEvent],
    limit: i64,
) -> (Vec<ChannelSummary>, Vec<ChannelEvent>) {
    let bounded = bounded_limit(limit) as usize;
    let kept = if events.len() > bounded {
        events[events.len() - bounded..].to_vec()
    } else {
        events.to_vec()
    };
    let channels = summarize_channels(&kept);
    (channels, kept)
}

fn summarize_channels(events: &[ChannelEvent]) -> Vec<ChannelSummary> {
    let mut order = Vec::new();
    let mut grouped: HashMap<String, Vec<ChannelEvent>> = HashMap::new();
    for event in events {
        if !grouped.contains_key(&event.channel) {
            order.push(event.channel.clone());
        }
        grouped
            .entry(event.channel.clone())
            .or_default()
            .push(event.clone());
    }
    let mut summaries = order
        .into_iter()
        .map(|channel| {
            let channel_events = grouped.remove(&channel).unwrap_or_default();
            summary_for_channel(&channel, &channel_events)
        })
        .collect::<Vec<_>>();
    summaries.sort_by(|left, right| {
        right
            .last_event_at
            .cmp(&left.last_event_at)
            .then_with(|| left.channel.cmp(&right.channel))
    });
    summaries
}

fn summary_for_channel(channel: &str, events: &[ChannelEvent]) -> ChannelSummary {
    let mut subscribers = BTreeSet::new();
    let mut batches = Vec::new();
    let mut emits = 0u64;
    let mut matches = 0u64;
    let mut last_event_at = 0i64;
    for event in events {
        last_event_at = last_event_at.max(event.created_at);
        if event.kind == "emit" {
            emits += 1;
        } else {
            matches += 1;
            if let Some(trigger) = &event.trigger_id {
                subscribers.insert(trigger.clone());
            }
            if event.batch_label.is_some() {
                batches.push(event.clone());
            }
        }
    }
    let fanout = if emits > 0 {
        (matches as f64 / emits as f64 * 100.0).round() / 100.0
    } else {
        matches as f64
    };
    let recent_start = events.len().saturating_sub(8);
    ChannelSummary {
        channel: channel.to_string(),
        emits,
        matches,
        fanout,
        subscribers: subscribers.into_iter().collect(),
        batches,
        last_event_at,
        recent: events[recent_start..].to_vec(),
    }
}

fn event_from_emit(emit: &Value, fallback_ts_ms: i64) -> Option<ChannelEvent> {
    let event_id = string_field(emit, "eventId", "event_id")?.to_string();
    let channel = string_field(emit, "nameResolved", "name_resolved")
        .unwrap_or_default()
        .to_string();
    let emitted_by = string_field(emit, "emittedBy", "emitted_by")
        .unwrap_or_default()
        .trim();
    let actor = if emitted_by.is_empty() {
        "agent".to_string()
    } else {
        emitted_by.to_string()
    };
    let created_at = timestamp_field(emit, "createdAt", "emitted_at").unwrap_or(fallback_ts_ms);
    let scope = string_field(emit, "scope", "scope").unwrap_or_default();
    let scope_id = string_field(emit, "scopeId", "scope_id").unwrap_or_default();
    let payload_hash = string_field(emit, "payloadHash", "payload_hash").unwrap_or_default();
    Some(ChannelEvent {
        id: format!("emit:{event_id}"),
        kind: "emit",
        channel,
        event_id,
        actor,
        created_at,
        scope_label: scope_label(scope, scope_id),
        payload_preview: payload_preview(emit.get("payload"), payload_hash),
        batch_label: None,
        trigger_id: None,
        binding_key: None,
        matched_session_id: None,
        raw: emit.clone(),
    })
}

fn event_from_match(channel_match: &Value, fallback_ts_ms: i64) -> Option<ChannelEvent> {
    let event_id = string_field(channel_match, "eventId", "event_id")?.to_string();
    let trigger_id = string_field(channel_match, "triggerId", "trigger_id")
        .unwrap_or_default()
        .to_string();
    let binding_key = string_field(channel_match, "bindingKey", "binding_key")
        .unwrap_or_default()
        .to_string();
    let channel = string_field(channel_match, "nameResolved", "name_resolved")
        .unwrap_or_default()
        .to_string();
    let handler_kind =
        string_field(channel_match, "handlerKind", "handler_kind").unwrap_or("handler");
    let actor = if trigger_id.trim().is_empty() {
        handler_kind.to_string()
    } else {
        trigger_id.clone()
    };
    let created_at =
        timestamp_field(channel_match, "createdAt", "matched_at").unwrap_or(fallback_ts_ms);
    let scope = string_field(channel_match, "scope", "scope").unwrap_or_default();
    let scope_id = string_field(channel_match, "scopeId", "scope_id").unwrap_or_default();
    Some(ChannelEvent {
        id: format!("match:{event_id}:{trigger_id}:{binding_key}"),
        kind: "match",
        channel,
        event_id,
        actor,
        created_at,
        scope_label: scope_label(scope, scope_id),
        payload_preview: None,
        batch_label: channel_batch_label(channel_match),
        trigger_id: Some(trigger_id),
        binding_key: Some(binding_key),
        matched_session_id: string_field(
            channel_match,
            "matchedInSessionId",
            "matched_in_session_id",
        )
        .map(str::to_string),
        raw: channel_match.clone(),
    })
}

fn channel_batch_label(channel_match: &Value) -> Option<String> {
    let batch = channel_match.get("batch").unwrap_or(channel_match);
    let event_ids = batch
        .get("batchEventIds")
        .or_else(|| batch.get("constituent_event_ids"))
        .and_then(Value::as_array)
        .map(|ids| ids.len())
        .unwrap_or(0) as i64;
    let size = batch
        .get("batchSize")
        .or_else(|| batch.get("count"))
        .and_then(Value::as_i64)
        .unwrap_or(event_ids);
    if size <= 0 && event_ids <= 0 {
        return None;
    }
    let count = size.max(event_ids);
    let mut parts = vec![if event_ids > 0 && event_ids != count {
        format!("batch {event_ids}/{count}")
    } else {
        format!("batch {count}")
    }];
    if let Some(window) = batch.get("batchWindowMs").and_then(Value::as_i64) {
        parts.push(format!("window {}", format_duration(window)));
    }
    if let Some(key) = batch.get("batchKey").and_then(Value::as_str) {
        parts.push(format!("key {key}"));
    }
    if event_ids > 0 {
        let ids = batch
            .get("batchEventIds")
            .or_else(|| batch.get("constituent_event_ids"))
            .and_then(Value::as_array)
            .map(|values| {
                values
                    .iter()
                    .filter_map(Value::as_str)
                    .map(|id| id.chars().take(8).collect::<String>())
                    .collect::<Vec<_>>()
                    .join(",")
            })
            .unwrap_or_default();
        parts.push(format!("events {ids}"));
    }
    Some(crate::metadata_line::join_metadata(&parts))
}

fn string_field<'a>(value: &'a Value, camel: &str, snake: &str) -> Option<&'a str> {
    value
        .get(camel)
        .or_else(|| value.get(snake))
        .and_then(Value::as_str)
}

fn timestamp_field(value: &Value, camel: &str, snake: &str) -> Option<i64> {
    let value = value.get(camel).or_else(|| value.get(snake))?;
    value.as_i64().or_else(|| {
        value
            .get("unix_ms")
            .or_else(|| value.get("unixMs"))
            .and_then(Value::as_i64)
    })
}

fn payload_preview(payload: Option<&Value>, payload_hash: &str) -> Option<String> {
    let serialized = serialize_payload(payload);
    if !serialized.is_empty() {
        return Some(truncate(&serialized, 120));
    }
    let hash = payload_hash.rsplit(':').next().unwrap_or(payload_hash);
    if hash.is_empty() {
        None
    } else {
        Some(format!(
            "payload hash {}",
            hash.chars().take(12).collect::<String>()
        ))
    }
}

fn serialize_payload(payload: Option<&Value>) -> String {
    match payload {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(text)) => text.clone(),
        Some(other) => serde_json::to_string(other).unwrap_or_default(),
    }
}

fn scope_label(scope: &str, scope_id: &str) -> String {
    let trimmed_scope = if scope.trim().is_empty() {
        "scope"
    } else {
        scope.trim()
    };
    let trimmed_scope_id = scope_id.trim();
    if trimmed_scope_id.is_empty() {
        trimmed_scope.to_string()
    } else {
        format!("{trimmed_scope} {trimmed_scope_id}")
    }
}

fn truncate(text: &str, max: usize) -> String {
    let chars = text.chars().collect::<Vec<_>>();
    if chars.len() <= max {
        return text.to_string();
    }
    let keep = max.saturating_sub(3);
    let head = chars.into_iter().take(keep).collect::<String>();
    format!("{head}...")
}

pub fn format_fanout(fanout: f64) -> String {
    if fanout.fract() == 0.0 {
        format!("{}", fanout as i64)
    } else {
        let mut value = format!("{fanout}");
        if value.contains('.') {
            value = value
                .trim_end_matches('0')
                .trim_end_matches('.')
                .to_string();
        }
        value
    }
}

fn format_duration(milliseconds: i64) -> String {
    if milliseconds < 1000 {
        return format!("{milliseconds}ms");
    }
    format_elapsed_seconds((milliseconds as f64 / 1000.0).round() as i64, false)
}

pub fn format_age(timestamp: i64) -> String {
    let seconds = (((now_millis() - timestamp) as f64) / 1000.0)
        .round()
        .max(0.0) as i64;
    format_elapsed_seconds(seconds, true)
}

/// Largest whole unit of `seconds`. Rounding once, up front, keeps a value
/// just under a boundary from printing as `60s` or `60m`.
fn format_elapsed_seconds(seconds: i64, with_days: bool) -> String {
    match seconds {
        0..=59 => format!("{seconds}s"),
        60..=3599 => format!("{}m", seconds / 60),
        3600..=86399 => format!("{}h", seconds / 3600),
        _ if with_days => format!("{}d", seconds / 86400),
        _ => format!("{}h", seconds / 3600),
    }
}

fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis() as i64)
        .unwrap_or(0)
}

fn pad_end(text: &str, width: usize) -> String {
    let len = text.chars().count();
    if len >= width {
        text.to_string()
    } else {
        format!("{text}{}", " ".repeat(width - len))
    }
}

fn pad_start(text: &str, width: usize) -> String {
    let len = text.chars().count();
    if len >= width {
        text.to_string()
    } else {
        format!("{}{text}", " ".repeat(width - len))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn duration_rounds_once_before_choosing_the_unit() {
        assert_eq!(format_duration(59_500), "1m");
        assert_eq!(format_duration(3_599_000), "59m");
        assert_eq!(format_duration(5_400_000), "1h");
        assert_eq!(format_elapsed_seconds(172_800, true), "2d");
    }

    fn stored(custom_type: &str, payload: Value, event_id: u64, ts_ms: i64) -> StoredEvent {
        StoredEvent {
            event_id,
            session_id: "sess-1".to_string(),
            tenant_id: None,
            parent_event_id: None,
            actor: None,
            kind: SessionEventKind::Custom {
                custom_type: custom_type.to_string(),
            },
            payload,
            tags: Vec::new(),
            headers: Default::default(),
            ts_ms,
            ts: iso_from_millis(ts_ms),
            record_hash: format!("sha256:{event_id}"),
            prev_hash: None,
            signed_by: None,
        }
    }

    #[test]
    fn canonical_events_fold_emits_and_matches() {
        let stored = vec![
            stored(
                "channel_emit_receipt",
                json!({
                    "event_id": "evt-a",
                    "name_resolved": "deploys",
                    "scope": "tenant",
                    "scope_id": "t1",
                    "payload_hash": "sha256:abcdef",
                    "payload": { "ok": true },
                    "emitted_by": "agent-x"
                }),
                1,
                1000,
            ),
            stored(
                "channel_match_receipt",
                json!({
                    "event_id": "evt-a",
                    "trigger_id": "trig-1",
                    "binding_key": "bind-1",
                    "name_resolved": "deploys",
                    "scope": "tenant",
                    "scope_id": "t1",
                    "handler_kind": "pipeline"
                }),
                2,
                2000,
            ),
        ];
        let session = channel_session_from_events("sess-1", &stored);
        assert_eq!(session.id, "sess-1");
        assert_eq!(session.events.len(), 2);
        let (channels, events) = channel_snapshot_from_messages(&session.events, DEFAULT_LIMIT);
        assert_eq!(events.len(), 2);
        assert_eq!(channels.len(), 1);
        let channel = &channels[0];
        assert_eq!(channel.channel, "deploys");
        assert_eq!(channel.emits, 1);
        assert_eq!(channel.matches, 1);
        assert_eq!(channel.fanout, 1.0);
        assert_eq!(channel.subscribers, vec!["trig-1".to_string()]);
    }

    #[test]
    fn find_event_matches_by_prefix_then_channel() {
        let stored = stored(
            "channel_emit",
            json!({
                "transcript_event": {
                    "transcriptKind": "channel_emit",
                    "channelEmit": {
                    "eventId": "evt-12345",
                    "nameResolved": "alerts",
                    "scope": "tenant",
                    "scopeId": "x",
                    "payloadHash": "",
                    "payload": null,
                    "emittedBy": "",
                    "createdAt": 5,
                    "inserted": true
                    }
                }
            }),
            1,
            5,
        );
        let session = channel_session_from_events("s", &[stored]);
        let (channels, events) = channel_snapshot_from_messages(&session.events, DEFAULT_LIMIT);
        let catalog = ChannelCatalog {
            project_root: ".".to_string(),
            session_id: session.id,
            channels,
            events,
        };
        assert!(matches!(
            find_channel_record(&catalog, Some("evt-123")),
            Some(ChannelMatchRecord::Event(_))
        ));
        assert!(matches!(
            find_channel_record(&catalog, Some("alerts")),
            Some(ChannelMatchRecord::Summary(_))
        ));
        assert!(find_channel_record(&catalog, Some("nope")).is_none());
    }

    #[test]
    fn empty_table_renders_placeholder() {
        assert_eq!(format_channels_table(&[]), "No channel receipts observed.");
    }
}
