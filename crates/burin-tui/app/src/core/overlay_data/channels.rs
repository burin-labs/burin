use burin_tui_state::{SessionTimelineNode, SessionTimelineStore};
use burin_tui_util::channel_catalog::{
    format_age, format_fanout, load_channel_catalog, ChannelSummary, DEFAULT_LIMIT,
};

use super::one_line_preview;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ChannelPane {
    pub session_id: Option<String>,
    pub summary: Option<String>,
    pub total_channels: usize,
    pub total_events: usize,
    pub rows: Vec<ChannelPaneRow>,
    pub empty_message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChannelPaneRow {
    pub title: String,
    pub detail: String,
}

pub fn channel_pane(
    project_root: &str,
    session_id: Option<&str>,
    harn_timeline: &SessionTimelineStore,
) -> ChannelPane {
    if harn_timeline.channel_count() > 0
        || (harn_timeline.is_loaded() && harn_timeline.last_error().is_none())
    {
        return harn_channel_pane(harn_timeline, session_id);
    }
    let mut fallback = channel_catalog_pane(project_root, session_id);
    if !fallback.rows.is_empty() {
        fallback.summary = fallback
            .summary
            .map(|summary| format!("Offline fallback: {summary}"));
    }
    fallback
}

pub fn channel_catalog_pane(project_root: &str, session_id: Option<&str>) -> ChannelPane {
    match load_channel_catalog(project_root, session_id, DEFAULT_LIMIT) {
        Ok(Some(catalog)) => {
            let rows = catalog
                .channels
                .iter()
                .map(channel_pane_row)
                .collect::<Vec<_>>();
            ChannelPane {
                session_id: Some(catalog.session_id.clone()),
                summary: Some(format!("Session: {}", catalog.session_id)),
                total_channels: catalog.channels.len(),
                total_events: catalog.events.len(),
                empty_message: if rows.is_empty() {
                    burin_tui_util::localization::translate(
                        "No channel receipts observed in this session.",
                    )
                    .to_string()
                } else {
                    String::new()
                },
                rows,
            }
        }
        Ok(None) => ChannelPane {
            session_id: session_id.map(ToString::to_string),
            empty_message: match session_id {
                Some(id) => burin_tui_util::localized_format!(
                    "No saved conversation matches session {id}.",
                    id = id
                ),
                None => burin_tui_util::localization::translate(
                    "No saved conversation sessions found for channel receipts.",
                )
                .to_string(),
            },
            ..ChannelPane::default()
        },
        Err(error) => ChannelPane {
            session_id: session_id.map(ToString::to_string),
            empty_message: burin_tui_util::localized_format!(
                "Could not read channel receipts: {error}",
                error = error
            ),
            ..ChannelPane::default()
        },
    }
}

#[derive(Clone, Debug)]
struct HarnChannelEvent {
    channel: String,
    event_id: String,
    kind: &'static str,
    actor: String,
    occurred_at_ms: i64,
    batch_label: Option<String>,
    trigger_id: Option<String>,
    emit_link: Option<String>,
}

fn harn_channel_pane(
    harn_timeline: &SessionTimelineStore,
    session_id: Option<&str>,
) -> ChannelPane {
    let mut events = harn_timeline
        .nodes()
        .iter()
        .filter(|node| matches!(node.category.as_str(), "channel" | "channel_audit"))
        .filter_map(harn_channel_event)
        .collect::<Vec<_>>();
    events.sort_by(|left, right| {
        left.occurred_at_ms
            .cmp(&right.occurred_at_ms)
            .then_with(|| left.event_id.cmp(&right.event_id))
    });

    let mut order = Vec::new();
    let mut grouped: std::collections::HashMap<String, Vec<HarnChannelEvent>> =
        std::collections::HashMap::new();
    for event in events {
        if !grouped.contains_key(&event.channel) {
            order.push(event.channel.clone());
        }
        grouped
            .entry(event.channel.clone())
            .or_default()
            .push(event);
    }

    let mut summaries = order
        .into_iter()
        .map(|channel| {
            let events = grouped.remove(&channel).unwrap_or_default();
            harn_channel_row(&channel, &events)
        })
        .collect::<Vec<_>>();
    summaries.sort_by(|left, right| {
        right
            .0
            .cmp(&left.0)
            .then_with(|| left.1.title.cmp(&right.1.title))
    });
    let rows = summaries
        .into_iter()
        .map(|(_, row)| row)
        .collect::<Vec<_>>();
    ChannelPane {
        session_id: harn_timeline
            .session_id()
            .map(ToString::to_string)
            .or_else(|| session_id.map(ToString::to_string)),
        summary: Some(format!(
            "Harn timeline: {} node(s)",
            harn_timeline.channel_count()
        )),
        total_channels: rows.len(),
        total_events: harn_timeline.channel_count(),
        empty_message: if rows.is_empty() {
            burin_tui_util::localization::translate(
                "No channel receipts observed in Harn timeline.",
            )
            .to_string()
        } else {
            String::new()
        },
        rows,
    }
}

fn harn_channel_event(node: &SessionTimelineNode) -> Option<HarnChannelEvent> {
    let event_id = string_attr(node, "event_id")
        .or_else(|| node.links.iter().find_map(|link| link.event_id.clone()))
        .unwrap_or_else(|| node.id.clone());
    let kind = if node.links.iter().any(|link| link.kind == "channel_emit")
        || node.kind.contains("match")
        || node.id.contains(":match:")
    {
        "match"
    } else {
        "emit"
    };
    let actor = if kind == "match" {
        string_attr(node, "trigger_id")
            .or_else(|| string_attr(node, "handler_kind"))
            .unwrap_or_else(|| "handler".to_string())
    } else {
        string_attr(node, "emitted_by").unwrap_or_else(|| "agent".to_string())
    };
    let emit_link = node
        .links
        .iter()
        .find(|link| link.kind == "channel_emit")
        .and_then(|link| link.target_id.clone().or_else(|| link.event_id.clone()));
    Some(HarnChannelEvent {
        channel: if node.name.trim().is_empty() {
            node.kind.clone()
        } else {
            node.name.clone()
        },
        event_id,
        kind,
        actor,
        occurred_at_ms: node
            .occurred_at_ms
            .or_else(|| node.start_ms.and_then(|value| i64::try_from(value).ok()))
            .unwrap_or(0),
        batch_label: harn_batch_label(&node.attributes),
        trigger_id: string_attr(node, "trigger_id"),
        emit_link,
    })
}

fn harn_channel_row(channel: &str, events: &[HarnChannelEvent]) -> (i64, ChannelPaneRow) {
    let mut emits = 0u64;
    let mut matches = 0u64;
    let mut subscribers = std::collections::BTreeSet::new();
    let mut last_event_at = 0i64;
    let mut recent = None;
    let mut batch_count = 0usize;
    for event in events {
        last_event_at = last_event_at.max(event.occurred_at_ms);
        recent = Some(event);
        if event.kind == "emit" {
            emits += 1;
        } else {
            matches += 1;
            if let Some(trigger_id) = &event.trigger_id {
                subscribers.insert(trigger_id.clone());
            }
            if event.batch_label.is_some() {
                batch_count += 1;
            }
        }
    }
    let fanout = if emits > 0 {
        (matches as f64 / emits as f64 * 100.0).round() / 100.0
    } else {
        matches as f64
    };
    let subscribers = if subscribers.is_empty() {
        "-".to_string()
    } else {
        one_line_preview(&subscribers.into_iter().collect::<Vec<_>>().join(", "))
    };
    let mut detail = format!(
        "emits {} | matches {} | fanout {} | subscribers {} | last {}",
        emits,
        matches,
        format_fanout(fanout),
        subscribers,
        format_age(last_event_at)
    );
    if batch_count > 0 {
        detail.push_str(&format!(" | batches {batch_count}"));
    }
    if let Some(event) = recent {
        detail.push_str(" | recent ");
        detail.push_str(event.kind);
        detail.push(' ');
        detail.push_str(&event.event_id);
        detail.push_str(" by ");
        detail.push_str(&event.actor);
        if event.kind == "match" {
            if let Some(emit_link) = &event.emit_link {
                detail.push_str(" | linked emit ");
                detail.push_str(emit_link);
            }
        }
    }
    (
        last_event_at,
        ChannelPaneRow {
            title: channel.to_string(),
            detail,
        },
    )
}

fn string_attr(node: &SessionTimelineNode, key: &str) -> Option<String> {
    node.attributes
        .get(key)
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .map(str::to_string)
}

fn harn_batch_label(attributes: &serde_json::Value) -> Option<String> {
    let batch = attributes.get("batch")?;
    let count = batch
        .get("size")
        .or_else(|| batch.get("count"))
        .and_then(serde_json::Value::as_u64)
        .or_else(|| {
            batch
                .get("constituent_event_ids")
                .and_then(serde_json::Value::as_array)
                .map(|ids| ids.len() as u64)
        })?;
    if count == 0 {
        None
    } else {
        Some(burin_tui_util::localized_format!(
            "batch {count}",
            count = count
        ))
    }
}

fn channel_pane_row(channel: &ChannelSummary) -> ChannelPaneRow {
    let subscribers = if channel.subscribers.is_empty() {
        "-".to_string()
    } else {
        one_line_preview(&channel.subscribers.join(", "))
    };
    let mut detail = format!(
        "emits {} | matches {} | fanout {} | subscribers {} | last {}",
        channel.emits,
        channel.matches,
        format_fanout(channel.fanout),
        subscribers,
        format_age(channel.last_event_at)
    );
    if let Some(event) = channel.recent.last() {
        detail.push_str(" | recent ");
        detail.push_str(event.kind);
        detail.push(' ');
        detail.push_str(&event.event_id);
    }
    ChannelPaneRow {
        title: channel.channel.clone(),
        detail,
    }
}
