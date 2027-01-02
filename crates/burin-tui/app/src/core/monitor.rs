use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::Result;
use burin_tui_engine::{
    signal_dispatch::{batch_reminder, MonitorSession},
    AcpClientTransport,
};
use serde_json::{json, Value};

use super::App;

pub use burin_tui_engine::signal_dispatch::MONITOR_TASK;

#[derive(Default)]
pub struct MonitorDelivery {
    session: String,
    service: Option<MonitorSession>,
    recovered: bool,
    next_wake: Option<Instant>,
    pending: Option<Value>,
    sent: Vec<String>,
    in_flight: bool,
    completed: bool,
    pub paused: bool,
}

pub fn resume(app: &mut App) {
    if app.monitor_delivery.paused {
        // Accepted output survives cancellation in the canonical journal.
        app.monitor_delivery = MonitorDelivery::default();
    }
}

pub fn pause(app: &mut App) {
    app.monitor_delivery.paused = true;
}

fn wake_ready(app: &App) -> bool {
    !app.monitor_delivery.paused
        && !app.turn_in_flight()
        && app.monitor_delivery.pending.is_some()
        && app
            .monitor_delivery
            .next_wake
            .is_none_or(|due| due <= Instant::now())
}

pub async fn poll(app: &mut App, transport: &dyn AcpClientTransport) -> Result<bool> {
    let Some(session) = app.session_id.clone() else {
        return Ok(false);
    };
    if !app.signal_settings.enabled {
        pause(app);
        return Ok(false);
    }
    if app.monitor_delivery.paused {
        return Ok(false);
    }
    let Some(projection) = transport.session_run_record_projection() else {
        return Ok(false);
    };
    if app.monitor_delivery.session != session {
        app.monitor_delivery = MonitorDelivery {
            session: session.clone(),
            service: Some(
                projection
                    .monitor_session(&session, app.signal_settings.dispatch_interval_seconds)?,
            ),
            ..Default::default()
        };
    }
    let service = app
        .monitor_delivery
        .service
        .clone()
        .expect("selected local monitor session");
    if !app.turn_in_flight() && app.monitor_delivery.completed {
        for batch in app.monitor_delivery.sent.clone() {
            service.complete(&batch).await?;
            app.monitor_delivery.sent.retain(|sent| sent != &batch);
        }
        app.monitor_delivery.completed = false;
    }
    let pending = service
        .poll(&app.monitor_delivery.sent, !app.monitor_delivery.recovered)
        .await?;
    app.monitor_delivery.recovered = true;
    if let Some(batch) = pending {
        app.monitor_delivery.pending = Some(batch);
    }
    // Capture continues during tools and turns. Harn 181 serializes ordinary
    // reminder RPCs behind a running prompt, so use one paced wake after that
    // turn settles rather than an ineffective in-turn reminder request.
    if !wake_ready(app) {
        return Ok(false);
    }
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_millis()
        .try_into()?;
    let delay = service.reserve_wake(now).await?;
    if delay > 0 {
        app.monitor_delivery.next_wake = Some(Instant::now() + Duration::from_millis(delay));
        return Ok(false);
    }
    let batch = app.monitor_delivery.pending.take().expect("pending batch");
    app.monitor_delivery.sent = batch["batch_ids"]
        .as_array()
        .expect("journal batch ids")
        .iter()
        .filter_map(|id| id.as_str().map(str::to_owned))
        .collect();
    let blocks = vec![
        json!({"type": "text", "text": MONITOR_TASK.trim()}),
        json!({"type": "text", "text": batch_reminder(&batch)["body"]}),
    ];
    app.monitor_delivery.in_flight = true;
    app.note_burin_wrote(MONITOR_TASK);
    app.submit_prompt_blocks(transport, MONITOR_TASK, blocks)?;
    app.monitor_delivery.next_wake = None;
    Ok(true)
}

/// Only the ordinary prompt's typed terminal result settles its monitor batch.
pub fn turn_settled(app: &mut App, completed: bool) {
    if !app.monitor_delivery.in_flight {
        return;
    }
    app.monitor_delivery.in_flight = false;
    if completed && !app.monitor_delivery.paused {
        app.monitor_delivery.completed = true;
    } else {
        app.monitor_delivery.paused = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_sessions_keep_the_batch_without_admitting_a_monitor_turn() {
        let mut app = App::new_with_project_root(".");
        app.monitor_delivery.pending = Some(json!({"batch_ids": ["one", "two"]}));
        app.active_prompt_id = Some(42);
        assert!(!wake_ready(&app));
        turn_settled(&mut app, true);
        assert!(
            !app.monitor_delivery.completed,
            "a user turn is not monitor delivery"
        );
        assert_eq!(
            app.monitor_delivery.pending.as_ref().unwrap()["batch_ids"],
            json!(["one", "two"])
        );
        app.active_prompt_id = None;
        assert!(wake_ready(&app));
    }

    #[test]
    fn a_monitor_batch_requires_successful_uncancelled_prompt_completion() {
        let mut app = App::new_with_project_root(".");
        app.monitor_delivery.sent = vec!["batch".into()];
        app.monitor_delivery.in_flight = true;
        turn_settled(&mut app, true);
        assert!(app.monitor_delivery.completed);
        for cancelled in [false, true] {
            let mut failed = App::new_with_project_root(".");
            failed.monitor_delivery.in_flight = true;
            failed.monitor_delivery.paused = cancelled;
            turn_settled(&mut failed, cancelled);
            assert!(!failed.monitor_delivery.completed);
            assert!(failed.monitor_delivery.paused);
        }
    }

    #[test]
    fn person_resume_recovers_the_journal_without_old_in_memory_delivery_state() {
        let mut app = App::new_with_project_root(".");
        app.monitor_delivery.paused = true;
        app.monitor_delivery.recovered = true;
        app.monitor_delivery.sent = vec!["batch".into()];
        app.monitor_delivery.in_flight = true;
        resume(&mut app);
        assert!(!app.monitor_delivery.paused);
        assert!(!app.monitor_delivery.recovered);
        assert!(app.monitor_delivery.sent.is_empty());
        assert!(!app.monitor_delivery.in_flight);
    }
}
