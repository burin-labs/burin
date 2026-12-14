//! Clear a session's goal off the render thread and hold new work until it is safe.

use burin_tui_util::harn_driver;
use serde_json::{json, Map, Value};

use super::{App, BackgroundUpdate};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SessionGoalClearState {
    Running,
    Failed,
}

impl App {
    pub(crate) fn session_goal_clear_pending_or_failed(&self) -> bool {
        self.session_id
            .as_ref()
            .is_some_and(|id| self.session_goal_clears.contains_key(id))
    }

    pub(crate) fn session_goal_clear_failed(&self) -> bool {
        self.session_id.as_ref().is_some_and(|id| {
            self.session_goal_clears.get(id) == Some(&SessionGoalClearState::Failed)
        })
    }

    pub(crate) fn start_session_goal_clear(&mut self) {
        let Some(session_id) = self.session_id.clone() else {
            return;
        };
        if self.session_goal_clears.get(&session_id) == Some(&SessionGoalClearState::Running) {
            return;
        }
        self.session_goal_clears
            .insert(session_id.clone(), SessionGoalClearState::Running);
        let project_root = self.project_root.clone();
        let mut extra = Map::new();
        extra.insert("session_goal_id".into(), json!(session_id));
        extra.insert("source".into(), json!("tui"));
        let sender = self.background_sender();
        std::thread::spawn(move || {
            let result = harn_driver::run_pipeline(
                &project_root,
                "session-goal",
                &["clear".into()],
                false,
                &extra,
            )
            .map_err(|error| error.to_string())
            .and_then(|value| {
                if value
                    .get("exit_code")
                    .and_then(Value::as_i64)
                    .is_some_and(|code| code != 0)
                    || value.get("error").is_some_and(|error| !error.is_null())
                {
                    Err("goal cleanup failed".into())
                } else {
                    Ok(())
                }
            });
            let _ = sender.send(BackgroundUpdate::SessionGoalCleared { session_id, result });
        });
    }

    pub(super) fn finish_session_goal_clear(
        &mut self,
        session_id: String,
        result: Result<(), String>,
    ) {
        if self.session_goal_clears.get(&session_id) != Some(&SessionGoalClearState::Running) {
            return;
        }
        match result {
            Ok(()) => {
                self.session_goal_clears.remove(&session_id);
            }
            Err(_) => {
                self.session_goal_clears
                    .insert(session_id.clone(), SessionGoalClearState::Failed);
                if self.session_id.as_deref() == Some(session_id.as_str()) {
                    self.set_ui_notice_sticky(Some("Could not finish clearing the previous goal. Retry /clear before sending a message.".into()));
                }
            }
        }
    }
}
