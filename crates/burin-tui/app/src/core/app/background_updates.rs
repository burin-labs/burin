//! Apply completed worker updates on the UI thread.

use super::{App, BackgroundUpdate};

impl App {
    pub fn apply_background_update(&mut self, update: BackgroundUpdate) {
        match update {
            BackgroundUpdate::SessionGoalCleared { session_id, result } => {
                self.finish_session_goal_clear(session_id, result);
            }
            BackgroundUpdate::Notice(message) => self.set_notice(message),
            BackgroundUpdate::DoctorEngineOverdue { request_id } => {
                if self.pending_command_responses.contains_key(&request_id) {
                    self.set_ui_notice_sticky(Some(
                        burin_tui_util::localization::translate(
                            "Engine: no answer after 10 seconds. Run /restart-harn.",
                        )
                        .to_string(),
                    ));
                }
            }
            BackgroundUpdate::PromptSaveOverdue { ticket } => {
                super::super::actions::start_prompt_checkpoint(self, ticket);
            }
            BackgroundUpdate::PromptTakeBackOverdue { ticket } => {
                super::super::actions::finish_take_back(self, ticket, false);
            }
            BackgroundUpdate::ConnectedServiceReady { service, message } => {
                match burin_tui_util::connected_services::set_enabled(service.clone(), true) {
                    Ok(_) => match crate::commands::refresh_connected_services(self) {
                        Ok(_) => self.set_notice(message),
                        Err(error) => self.set_notice(burin_tui_util::localized_format!("{} setup finished, but could not refresh service availability: {error}", service.short_name(), error = error)),
                    },
                    Err(error) => self.set_notice(burin_tui_util::localized_format!("{} connected, but Burin could not enable it: {error}", service.short_name(), error = error)),
                }
            }
            BackgroundUpdate::ApprovalRequested { request, reply } => {
                self.park_program_approval(*request, reply);
            }
            // The frame loop normally handles this using the transport. If it
            // arrives here instead, return the unsent message to the composer.
            BackgroundUpdate::PromptCheckpointReady { ticket, .. } => {
                if self.pending_checkpoint_submission.as_ref().is_some_and(|pending| pending.ticket == ticket) {
                    if let Some(cancelled) = super::super::actions::cancel_pending_checkpoint_submission(self) {
                        let notice = match cancelled.deferred_command {
                            Some(command) => burin_tui_util::localized_format!("Message was not sent; please try again. Discarded queued {command}.", command = command),
                            None => burin_tui_util::localization::translate("Message was not sent; please try again.").to_string(),
                        };
                        self.set_notice(notice);
                    }
                }
            }
        }
    }
}
