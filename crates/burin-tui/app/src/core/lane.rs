//! Deterministic session-level continuation policy for `/lane`.
//!
//! This module decides *when* to continue or stop. Harn still owns everything
//! inside a turn. Keeping the clock/rate/spend/ripcord policy here makes the
//! product guardrails testable without an LLM and emits one durable receipt at
//! every decision boundary.
//!
//! A lane ripcord (`.burin/lane-outbox.ndjson` with `type`/`kind` `"ripcord"`)
//! is a terminal declaration: the task cannot complete without upstream action.
//! The first such entry after lane start stops the session as
//! `blocked_upstream`. Identical ripcord text appearing twice is a hard stop
//! even if the first append was missed.

use std::collections::VecDeque;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use burin_tui_engine::AcpClientTransport;
use burin_tui_util::lane_config::LaneConfig;
use serde_json::{json, Value};

use super::lane_outbox::{OutboxCursor, RipcordStop, RipcordStopReason};
use super::App;

const RECEIPT_SCHEMA: &str = "burin.lane.decision.v1";
const RECEIPT_PATH: &str = ".burin/lane-receipts.ndjson";

#[derive(Clone, Debug, PartialEq)]
pub enum LaneDecision {
    /// A completed turn stayed below the cap. This receipt is durable but need
    /// not add timeline noise.
    UnderCap { spent_usd: f64, cap_usd: f64 },
    /// The idle cadence elapsed and another prompt should begin.
    Continue { prompt: String },
    /// The hourly continuation ceiling delayed the next eligible wakeup.
    RateLimited { retry_after: Duration },
    /// A turn boundary crossed the cap; stop before another request starts.
    Offboard { spent_usd: f64, cap_usd: f64 },
    /// The lane declared an upstream block via outbox ripcord; stop before
    /// another verification / continuation attempt.
    BlockedUpstream {
        topic: String,
        text: String,
        reason: RipcordStopReason,
    },
}

#[derive(Clone, Debug)]
pub struct LaneState {
    config: LaneConfig,
    next_wakeup: Option<Instant>,
    continuations: VecDeque<Instant>,
    boundary_pending: bool,
    outbox: OutboxCursor,
}

impl Default for LaneState {
    fn default() -> Self {
        Self::new(LaneConfig::default(), Instant::now(), Path::new("."))
    }
}

impl LaneState {
    pub fn new(mut config: LaneConfig, now: Instant, project_root: &Path) -> Self {
        if config.validate().is_err()
            || (config.enabled && !Path::new(&config.charter_path).is_file())
        {
            config.enabled = false;
        }
        let next_wakeup = config
            .enabled
            .then_some(now + Duration::from_secs(config.interval_seconds));
        let outbox = if config.enabled {
            OutboxCursor::seed(project_root)
        } else {
            OutboxCursor::default()
        };
        Self {
            config,
            next_wakeup,
            continuations: VecDeque::new(),
            boundary_pending: false,
            outbox,
        }
    }

    pub fn config(&self) -> &LaneConfig {
        &self.config
    }

    pub fn is_active(&self) -> bool {
        self.config.enabled
    }

    pub fn start(&mut self, config: LaneConfig, now: Instant, project_root: &Path) {
        debug_assert!(config.enabled);
        self.config = config;
        self.next_wakeup = Some(now + Duration::from_secs(self.config.interval_seconds));
        self.continuations.clear();
        self.boundary_pending = false;
        // Seed past prior-session history so a fresh start does not immediately
        // stop on a stale ripcord, while still arming the duplicate-text guard.
        self.outbox = OutboxCursor::seed(project_root);
    }

    pub fn stop(&mut self) {
        self.config.enabled = false;
        self.next_wakeup = None;
        self.continuations.clear();
        self.boundary_pending = false;
        self.outbox = OutboxCursor::default();
    }

    pub fn note_turn_boundary(&mut self) {
        if self.is_active() {
            self.boundary_pending = true;
        }
    }

    /// Return a decision only at a meaningful boundary. Ordinary idle ticks
    /// return `None`, preventing receipt spam and needless redraws.
    pub fn evaluate(
        &mut self,
        now: Instant,
        spent_usd: f64,
        project_root: &Path,
    ) -> Option<LaneDecision> {
        if !self.is_active() {
            return None;
        }
        if let Some(stop) = self.outbox.scan_new(project_root) {
            return Some(self.blocked_upstream_decision(stop));
        }
        if self.boundary_pending {
            self.boundary_pending = false;
            if spent_usd >= self.config.spend_cap_usd {
                let decision = LaneDecision::Offboard {
                    spent_usd,
                    cap_usd: self.config.spend_cap_usd,
                };
                self.stop();
                return Some(decision);
            }
            return Some(LaneDecision::UnderCap {
                spent_usd,
                cap_usd: self.config.spend_cap_usd,
            });
        }

        let due = self.next_wakeup.is_some_and(|deadline| now >= deadline);
        if !due {
            return None;
        }
        // Starting or restoring lane mode can happen after this session has
        // already accrued usage. The timer is also a request boundary, so stop
        // here rather than allowing one unbudgeted continuation merely because
        // no lane-owned turn has completed since startup.
        if spent_usd >= self.config.spend_cap_usd {
            let decision = LaneDecision::Offboard {
                spent_usd,
                cap_usd: self.config.spend_cap_usd,
            };
            self.stop();
            return Some(decision);
        }
        // Defense in depth: a ripcord written between the turn boundary and the
        // idle timer must still prevent the next continuation prompt.
        if let Some(stop) = self.outbox.scan_new(project_root) {
            return Some(self.blocked_upstream_decision(stop));
        }
        let hour_ago = now.checked_sub(Duration::from_secs(60 * 60)).unwrap_or(now);
        while self
            .continuations
            .front()
            .is_some_and(|continued_at| *continued_at <= hour_ago)
        {
            self.continuations.pop_front();
        }
        if self.continuations.len() >= self.config.max_continuations_per_hour as usize {
            let eligible_at =
                self.continuations.front().copied().unwrap_or(now) + Duration::from_secs(60 * 60);
            let retry_after = eligible_at.saturating_duration_since(now);
            self.next_wakeup = Some(eligible_at);
            return Some(LaneDecision::RateLimited { retry_after });
        }

        self.continuations.push_back(now);
        self.next_wakeup = Some(now + Duration::from_secs(self.config.interval_seconds));
        Some(LaneDecision::Continue {
            prompt: continuation_prompt(&self.config.charter_path),
        })
    }

    pub fn status(&self, now: Instant, spent: burin_tui_state::Spent) -> String {
        if !self.is_active() {
            return burin_tui_util::localization::translate("Lane mode is stopped.").to_string();
        }
        let wake_in = self
            .next_wakeup
            .map(|at| at.saturating_duration_since(now).as_secs())
            .unwrap_or(0);
        let offboard = self.config.offboard_recipient.as_deref().unwrap_or(
            burin_tui_util::localization::translate("local receipt only"),
        );
        burin_tui_util::localized_format!(
            "Lane mode is active.\nCharter: {}\nWake in: {}s\nCadence: {}s\nContinuations: {}/hour\nSpend: {}${:.4} / ${:.2}\nOffboard channel: {}",
            self.config.charter_path,
            wake_in,
            self.config.interval_seconds,
            self.config.max_continuations_per_hour,
            spent.prefix(),
            spent.usd,
            self.config.spend_cap_usd,
            offboard,
        )
    }

    fn blocked_upstream_decision(&mut self, stop: RipcordStop) -> LaneDecision {
        let decision = LaneDecision::BlockedUpstream {
            topic: stop.topic,
            text: stop.text,
            reason: stop.reason,
        };
        self.stop();
        decision
    }
}

pub(super) fn handle_tick(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> anyhow::Result<bool> {
    let now = Instant::now();
    let spent_usd = app.runtime.total_cost_usd();
    let charter_path = app.lane.config().charter_path.clone();
    let offboard_recipient = app.lane.config().offboard_recipient.clone();
    let project_root = PathBuf::from(&app.project_root);
    let Some(decision) = app.lane.evaluate(now, spent_usd, &project_root) else {
        sync_lane_mode_projection(app);
        return Ok(false);
    };
    // evaluate() may have stopped the lane (spend / ripcord); project before
    // the next turn's pipeline_input is built.
    sync_lane_mode_projection(app);
    let per_model = if matches!(
        decision,
        LaneDecision::Offboard { .. } | LaneDecision::BlockedUpstream { .. }
    ) {
        match session_model_costs(app) {
            Ok(costs) => costs,
            Err(error) => json!({ "error": error.to_string(), "rows": [] }),
        }
    } else {
        Value::Array(Vec::new())
    };
    let mut receipt = receipt_value(
        &decision,
        app.session_id.as_deref(),
        &charter_path,
        per_model,
    );

    let mut continuation_prompt = None;
    match &decision {
        LaneDecision::UnderCap { .. } => {}
        LaneDecision::Continue { prompt } => continuation_prompt = Some(prompt.as_str()),
        LaneDecision::RateLimited { retry_after } => app.set_ui_notice(Some(format!(
            "Lane continuation limit reached; next wake in {}s.",
            retry_after.as_secs()
        ))),
        LaneDecision::Offboard { spent_usd, cap_usd } => {
            let config_persistence = disable_persisted_lane(app);
            let delivery = offboard_recipient.as_deref().map(|recipient| {
                burin_tui_host::peer_message::send_from_process(
                    Path::new(&app.project_root),
                    &json!({
                        "op": "send",
                        "from": app.session_id.as_deref().unwrap_or("lane"),
                        "to": recipient,
                        "kind": "offboard",
                        "text": format!(
                            "Lane auto-offboard: ${spent_usd:.4} reached the ${cap_usd:.2} session cap."
                        ),
                        "data": {
                            "type": "offboard",
                            "total_cost_usd": spent_usd,
                            "spend_cap_usd": cap_usd,
                            "per_model": receipt.get("perModel").cloned().unwrap_or(Value::Array(Vec::new())),
                        },
                    }),
                )
            });
            if let Value::Object(fields) = &mut receipt {
                fields.insert(
                    "offboardDelivery".to_string(),
                    delivery.unwrap_or_else(|| {
                        json!({
                            "sent": false,
                            "reason": "no offboardRecipient configured",
                        })
                    }),
                );
                fields.insert(
                    "configPersistence".to_string(),
                    match &config_persistence {
                        Ok(()) => json!({ "saved": true }),
                        Err(error) => json!({ "saved": false, "error": error }),
                    },
                );
            }
            crate::notify::notifier().fire_lane_offboard(
                &app.notification_config,
                &app.notification_project_name(),
                *spent_usd,
            );
            let persistence_suffix = config_persistence
                .err()
                .map(|error| format!(" Config could not be disabled: {error}"))
                .unwrap_or_default();
            app.set_ui_notice_sticky(Some(format!(
                "Lane stopped at ${spent_usd:.4} (cap ${cap_usd:.2}).{persistence_suffix}"
            )));
        }
        LaneDecision::BlockedUpstream {
            topic,
            text,
            reason,
        } => {
            let config_persistence = disable_persisted_lane(app);
            let delivery = offboard_recipient.as_deref().map(|recipient| {
                burin_tui_host::peer_message::send_from_process(
                    Path::new(&app.project_root),
                    &json!({
                        "op": "send",
                        "from": app.session_id.as_deref().unwrap_or("lane"),
                        "to": recipient,
                        "kind": "ripcord",
                        "text": text,
                        "data": {
                            "type": "blocked_upstream",
                            "reason": reason.as_str(),
                            "topic": topic,
                        },
                    }),
                )
            });
            if let Value::Object(fields) = &mut receipt {
                fields.insert("topic".to_string(), json!(topic));
                fields.insert("ripcordText".to_string(), json!(text));
                fields.insert(
                    "offboardDelivery".to_string(),
                    delivery.unwrap_or_else(|| {
                        json!({
                            "sent": false,
                            "reason": "no offboardRecipient configured",
                        })
                    }),
                );
                fields.insert(
                    "configPersistence".to_string(),
                    match &config_persistence {
                        Ok(()) => json!({ "saved": true }),
                        Err(error) => json!({ "saved": false, "error": error }),
                    },
                );
            }
            crate::notify::notifier().fire_lane_ripcord(
                &app.notification_config,
                &app.notification_project_name(),
                topic,
            );
            let persistence_suffix = config_persistence
                .err()
                .map(|error| format!(" Config could not be disabled: {error}"))
                .unwrap_or_default();
            let topic_label = if topic.trim().is_empty() {
                "something upstream".to_string()
            } else {
                topic.trim().to_string()
            };
            // The receipt above keeps `reason.as_str()`; the notice a person
            // reads gets the same fact without the protocol vocabulary.
            app.set_ui_notice_sticky(Some(format!(
                "Lane stopped, blocked on {topic_label}: {}. \
                 It needs you before it can continue.{persistence_suffix}",
                reason.describe()
            )));
        }
    }

    if let Err(error) = append_receipt(Path::new(&app.project_root), &receipt) {
        // An autonomy mechanism without receipts is fail-closed. Stop before a
        // timer decision can spend another token, even if config persistence is
        // also unavailable; the sticky notice keeps both failures visible.
        app.lane.stop();
        let persistence_error = disable_persisted_lane(app).err();
        let suffix = persistence_error
            .map(|error| format!(" Config could not be disabled: {error}"))
            .unwrap_or_default();
        app.set_ui_notice_sticky(Some(format!(
            "Lane receipt could not be saved: {error}.{suffix}"
        )));
        return Ok(true);
    }
    if let Some(prompt) = continuation_prompt {
        app.note_burin_wrote(prompt);
        app.submit_text(transport, prompt)?;
    }
    Ok(!matches!(decision, LaneDecision::UnderCap { .. }))
}

fn disable_persisted_lane(app: &App) -> Result<(), String> {
    let path = app
        .settings_config_path
        .as_deref()
        .ok_or_else(|| "could not resolve ~/.burin/config.json".to_string())?;
    burin_tui_util::lane_config::update_at_path(path, |config| {
        config.enabled = false;
    })
    .map(|_| ())
    .map_err(|error| error.to_string())
}

fn session_model_costs(app: &App) -> anyhow::Result<Value> {
    let Some(session_id) = app.session_id.as_deref() else {
        return Ok(Value::Array(Vec::new()));
    };
    let path = burin_tui_util::usage_store::project_usage_store_path(&app.project_root);
    let records = burin_tui_util::usage_store::read_records(path)?;
    let session_records = records
        .into_iter()
        .filter(|record| record.session_id == session_id)
        .collect::<Vec<_>>();
    Ok(Value::Array(
        burin_tui_util::usage_store::rollup_records(
            &session_records,
            burin_tui_util::usage_store::UsageWindow::All,
            burin_tui_util::usage_store::current_epoch_ms(),
        )
        .into_iter()
        .map(|row| {
            json!({
                "provider": row.provider,
                "model": row.model,
                "cost_usd": row.complete_cost_usd(),
                "known_cost_usd": row.known_cost_usd,
                "unpriced_calls": row.unpriced_calls,
                "usage_unknown_calls": row.usage_unknown_calls,
                "unreported_cost_records": row.unreported_cost_records,
                "unreported_usage_records": row.unreported_usage_records,
            })
        })
        .collect(),
    ))
}

pub fn receipt_value(
    decision: &LaneDecision,
    session_id: Option<&str>,
    charter_path: &str,
    per_model: Value,
) -> Value {
    let (action, reason, spent_usd, cap_usd, retry_after_seconds) = match decision {
        LaneDecision::UnderCap { spent_usd, cap_usd } => (
            "continue",
            "under_cap",
            Some(*spent_usd),
            Some(*cap_usd),
            None,
        ),
        LaneDecision::Continue { .. } => ("continue", "timer_elapsed", None, None, None),
        LaneDecision::RateLimited { retry_after } => (
            "wait",
            "hourly_continuation_limit",
            None,
            None,
            Some(retry_after.as_secs()),
        ),
        LaneDecision::Offboard { spent_usd, cap_usd } => (
            "offboard",
            "spend_cap_reached",
            Some(*spent_usd),
            Some(*cap_usd),
            None,
        ),
        LaneDecision::BlockedUpstream { reason, .. } => {
            ("ripcord", reason.as_str(), None, None, None)
        }
    };
    json!({
        "schema": RECEIPT_SCHEMA,
        "recordedAtMs": burin_tui_util::usage_store::current_epoch_ms(),
        "sessionId": session_id,
        "charterPath": charter_path,
        "action": action,
        "reason": reason,
        "spentUsd": spent_usd,
        "spendCapUsd": cap_usd,
        "retryAfterSeconds": retry_after_seconds,
        "perModel": per_model,
    })
}

pub fn append_receipt(project_root: &Path, receipt: &Value) -> anyhow::Result<PathBuf> {
    let path = project_root.join(RECEIPT_PATH);
    burin_tui_util::burin_dir::ensure_project_burin_dir(project_root)?;
    let mut file = burin_tui_util::private_state::open_private_append(&path)?;
    serde_json::to_writer(&mut file, receipt)?;
    file.write_all(b"\n")?;
    Ok(path)
}

fn continuation_prompt(charter_path: &str) -> String {
    format!(
        "Continue the standing lane charter at {charter_path}. Read the charter, poll the canonical coordination channel for work addressed to this lane, and take the highest-value unblocked owned task. If there is no work, end this turn without inventing any. Pre-existing or environmental suite failures recorded as known-red at the lane baseline are not yours to fix — report them with one outbox ripcord and stop. If you pull a ripcord, append one JSON line with type \"ripcord\" to .burin/lane-outbox.ndjson and end the turn — do not re-attempt the blocked work."
    )
}

/// Keep `runtime.pipeline_input.lane_mode` (and the suite-baseline flag arming
/// it implies) aligned with the process-local lane policy (bc#5160).
pub fn sync_lane_mode_projection(app: &App) {
    app.host_session_controls
        .set_lane_mode(app.lane.is_active());
}

#[cfg(test)]
mod tests {
    use super::super::lane_outbox::outbox_path;
    use super::*;
    use std::fs::OpenOptions;

    fn policy(charter: &Path) -> LaneConfig {
        LaneConfig {
            enabled: true,
            charter_path: charter.display().to_string(),
            interval_seconds: 10,
            max_continuations_per_hour: 1,
            spend_cap_usd: 2.0,
            offboard_recipient: None,
        }
    }

    fn append_outbox(project_root: &Path, line: &Value) {
        let path = outbox_path(project_root);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).expect("outbox dir");
        }
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .expect("outbox open");
        serde_json::to_writer(&mut file, line).expect("outbox write");
        file.write_all(b"\n").expect("outbox newline");
    }

    fn ripcord_line(topic: &str, text: &str) -> Value {
        json!({
            "from": "burin-dogfood",
            "to": ["control-claude"],
            "type": "ripcord",
            "topic": topic,
            "text": text,
        })
    }

    #[test]
    fn continues_only_when_idle_timer_is_due() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now, dir.path());

        assert_eq!(state.evaluate(now, 0.0, dir.path()), None);
        assert!(matches!(
            state.evaluate(now + Duration::from_secs(10), 0.0, dir.path()),
            Some(LaneDecision::Continue { .. })
        ));
        assert!(matches!(
            state.evaluate(now + Duration::from_secs(20), 0.0, dir.path()),
            Some(LaneDecision::RateLimited { .. })
        ));
    }

    #[test]
    fn cap_is_checked_at_turn_boundary_before_next_prompt() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now, dir.path());

        state.note_turn_boundary();
        assert!(matches!(
            state.evaluate(now, 2.01, dir.path()),
            Some(LaneDecision::Offboard { .. })
        ));
        assert!(!state.is_active());
        assert_eq!(
            state.evaluate(now + Duration::from_secs(20), 2.01, dir.path()),
            None
        );
    }

    #[test]
    fn every_boundary_below_cap_emits_under_cap_receipt() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now, dir.path());

        state.note_turn_boundary();
        assert_eq!(
            state.evaluate(now, 1.25, dir.path()),
            Some(LaneDecision::UnderCap {
                spent_usd: 1.25,
                cap_usd: 2.0,
            })
        );
    }

    #[test]
    fn due_timer_cannot_continue_an_already_over_cap_session() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now - Duration::from_secs(20), dir.path());

        assert!(matches!(
            state.evaluate(now, 2.5, dir.path()),
            Some(LaneDecision::Offboard { .. })
        ));
        assert!(!state.is_active());
    }

    #[test]
    fn durable_receipt_is_valid_append_only_json() {
        let dir = tempfile::tempdir().expect("tempdir");
        let decision = LaneDecision::Offboard {
            spent_usd: 2.5,
            cap_usd: 2.0,
        };
        let receipt = receipt_value(
            &decision,
            Some("session-1"),
            "/tmp/charter.md",
            json!([{"provider":"openai","model":"gpt","cost_usd":2.5}]),
        );
        let path = append_receipt(dir.path(), &receipt).expect("append");
        let line = std::fs::read_to_string(path).expect("read");
        let parsed: Value = serde_json::from_str(line.trim()).expect("json");
        assert_eq!(parsed["action"], "offboard");
        assert_eq!(parsed["reason"], "spend_cap_reached");
        assert_eq!(parsed["perModel"][0]["cost_usd"], 2.5);
    }

    #[test]
    fn first_outbox_ripcord_terminates_as_blocked_upstream() {
        // T0.5 shape: verification is impossible → one ripcord, then stop.
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now, dir.path());

        append_outbox(
            dir.path(),
            &ripcord_line(
                "upstream_socket_denied",
                "harn_driver workspace_service_status fails inside sandbox; need upstream grant",
            ),
        );
        state.note_turn_boundary();
        let decision = state
            .evaluate(now + Duration::from_secs(1), 0.5, dir.path())
            .expect("ripcord decision");
        assert_eq!(
            decision,
            LaneDecision::BlockedUpstream {
                topic: "upstream_socket_denied".to_string(),
                text:
                    "harn_driver workspace_service_status fails inside sandbox; need upstream grant"
                        .to_string(),
                reason: RipcordStopReason::BlockedUpstream,
            }
        );
        assert!(!state.is_active());
        assert_eq!(
            state.evaluate(now + Duration::from_secs(20), 0.5, dir.path()),
            None
        );

        let receipt = receipt_value(&decision, Some("s1"), charter.to_str().unwrap(), json!([]));
        assert_eq!(receipt["action"], "ripcord");
        assert_eq!(receipt["reason"], "blocked_upstream");
    }

    #[test]
    fn identical_ripcord_text_twice_hard_stops_even_if_first_was_missed() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let text = "same upstream blocker as before";
        append_outbox(dir.path(), &ripcord_line("topic_a", text));
        let now = Instant::now();
        // Seed absorbs the first emission (as if it was missed by an older
        // lane build); the identical second append is the hard stop.
        let mut state = LaneState::new(policy(&charter), now, dir.path());
        append_outbox(dir.path(), &ripcord_line("topic_a", text));
        state.note_turn_boundary();
        let decision = state
            .evaluate(now + Duration::from_secs(1), 0.1, dir.path())
            .expect("duplicate ripcord");
        assert!(matches!(
            decision,
            LaneDecision::BlockedUpstream {
                reason: RipcordStopReason::DuplicateText,
                ..
            }
        ));
        assert!(!state.is_active());
        let receipt = receipt_value(&decision, None, "charter", json!([]));
        assert_eq!(receipt["action"], "ripcord");
        assert_eq!(receipt["reason"], "duplicate_ripcord");
    }

    #[test]
    fn prior_session_ripcords_do_not_stop_a_fresh_lane_start() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        append_outbox(dir.path(), &ripcord_line("old", "stale ripcord"));
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now - Duration::from_secs(20), dir.path());

        assert!(matches!(
            state.evaluate(now, 0.0, dir.path()),
            Some(LaneDecision::Continue { .. })
        ));
        assert!(state.is_active());
    }

    #[test]
    fn ripcord_at_timer_boundary_blocks_continuation_prompt() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "work").expect("charter");
        let now = Instant::now();
        let mut state = LaneState::new(policy(&charter), now - Duration::from_secs(20), dir.path());
        append_outbox(
            dir.path(),
            &ripcord_line("blocked", "cannot verify; upstream red"),
        );

        let decision = state.evaluate(now, 0.0, dir.path()).expect("stop");
        assert!(matches!(
            decision,
            LaneDecision::BlockedUpstream {
                reason: RipcordStopReason::BlockedUpstream,
                ..
            }
        ));
        assert!(!state.is_active());
    }
}
