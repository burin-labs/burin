//! Open a fresh conversation without blocking the terminal or sending to the old one.

use burin_tui_engine::AcpClientTransport;
use serde_json::Value;

use super::App;

#[derive(Clone, Debug)]
enum Stage {
    New(u64),
    NeedModel(String),
    Model(String, u64),
    NeedEffort(String),
    Effort(String, u64),
    NeedMode(String),
    Mode(String, u64),
    Ready(String),
    Failed,
}

type ResetRequest = (String, &'static str, Value, fn(String, u64) -> Stage);

pub(crate) struct SessionReset {
    stage: Stage,
    model: Option<String>,
    effort: Option<String>,
}

impl App {
    pub(crate) fn session_reset_failed(&self) -> bool {
        self.pending_session_reset
            .as_ref()
            .is_some_and(|reset| matches!(reset.stage, Stage::Failed))
    }

    /// Why a reset cannot start now. Callers check this before any side effect.
    pub(crate) fn session_reset_refusal(&self) -> Option<&'static str> {
        if self.pending_session_load.is_some() || self.pending_session_recap_restore.is_some() {
            return Some("Wait for the conversation to finish loading before clearing it.");
        }
        if self.pending_model_config_change.is_some() {
            return Some("Wait for the model change to finish before clearing the conversation.");
        }
        None
    }

    pub(crate) fn start_session_reset(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        if let Some(refusal) = self.session_reset_refusal() {
            return Err(refusal.into());
        }
        if self.session_id.is_none() {
            return Ok(());
        }
        if self
            .pending_session_reset
            .as_ref()
            .is_some_and(|reset| !matches!(reset.stage, Stage::Failed))
        {
            return Ok(());
        }
        let mut params = burin_tui_engine::session_new_params_with_environment(
            &self.project_root,
            &transport.session_environment_policy(),
        );
        if self.workspace_checkpoint_on_new
            && burin_tui_util::workspace_trust::allows_project_programs(self.project_root.as_ref())
        {
            params["workspaceCheckpoint"] = Value::Bool(true);
        }
        let request_id = transport
            .request(burin_tui_protocol::method::SESSION_NEW, params)
            .map_err(|error| format!("Could not start a new conversation: {error}"))?;
        let selected = self.host_session_controls.selected_model();
        let effort = (!selected.reasoning_effort.is_empty() && selected.reasoning_effort != "auto")
            .then_some(selected.reasoning_effort.clone());
        self.pending_session_reset = Some(SessionReset {
            stage: Stage::New(request_id),
            model: selected.harn_selector(),
            effort,
        });
        Ok(())
    }

    pub(crate) fn handle_session_reset_response(&mut self, id: &Value, result: &Value) -> bool {
        let previous_session_id = self.session_id.clone();
        let Some(reset) = self.pending_session_reset.as_mut() else {
            return false;
        };
        let Some(id) = id.as_u64() else {
            return false;
        };
        reset.stage = match reset.stage.clone() {
            Stage::New(request) if request == id => {
                let Some(session_id) = result
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty() && Some(*id) != previous_session_id.as_deref())
                else {
                    reset.stage = Stage::Failed;
                    self.set_ui_notice_sticky(Some("Could not start a new conversation. Retry /clear before sending a message.".into()));
                    return true;
                };
                Stage::NeedModel(session_id.to_owned())
            }
            Stage::Model(session, request) if request == id => Stage::NeedEffort(session),
            Stage::Effort(session, request) if request == id => Stage::NeedMode(session),
            Stage::Mode(session, request) if request == id => Stage::Ready(session),
            _ => return false,
        };
        true
    }

    pub(crate) fn handle_session_reset_error(&mut self, id: &Value) -> bool {
        let Some(reset) = self.pending_session_reset.as_mut() else {
            return false;
        };
        let Some(id) = id.as_u64() else {
            return false;
        };
        if !matches!(&reset.stage, Stage::New(request) | Stage::Model(_, request) | Stage::Effort(_, request) | Stage::Mode(_, request) if *request == id)
        {
            return false;
        }
        reset.stage = Stage::Failed;
        self.set_ui_notice_sticky(Some(
            "Could not start a new conversation. Retry /clear before sending a message.".into(),
        ));
        true
    }

    pub(crate) fn fail_session_reset_on_engine_exit(&mut self) {
        if let Some(reset) = self.pending_session_reset.as_mut() {
            reset.stage = Stage::Failed;
        }
    }

    /// Advance on the event loop; every configuration response precedes the next request.
    pub(crate) fn request_queued_session_reset(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        loop {
            let Some(reset) = self.pending_session_reset.as_ref() else {
                return Ok(());
            };
            let stage = reset.stage.clone();
            let model = reset.model.clone();
            let effort = reset.effort.clone();
            let (session_id, method, params, next): ResetRequest = match stage {
                Stage::NeedModel(session_id) if model.is_some() => (
                    session_id.clone(),
                    burin_tui_protocol::method::SESSION_SET_CONFIG_OPTION,
                    burin_tui_protocol::session_set_config_option_params(
                        &session_id,
                        "model",
                        model.as_deref().unwrap(),
                    ),
                    Stage::Model,
                ),
                Stage::NeedModel(session_id) => {
                    self.pending_session_reset.as_mut().unwrap().stage =
                        Stage::NeedEffort(session_id);
                    continue;
                }
                Stage::NeedEffort(session_id) if effort.is_some() => (
                    session_id.clone(),
                    burin_tui_protocol::method::SESSION_SET_CONFIG_OPTION,
                    burin_tui_protocol::session_set_config_option_params(
                        &session_id,
                        "thought_level",
                        effort.as_deref().unwrap(),
                    ),
                    Stage::Effort,
                ),
                Stage::NeedEffort(session_id) => {
                    self.pending_session_reset.as_mut().unwrap().stage =
                        Stage::NeedMode(session_id);
                    continue;
                }
                // Match interactive startup; the product mode remains in runtime.
                Stage::NeedMode(session_id) => (
                    session_id.clone(),
                    burin_tui_protocol::method::SESSION_SET_MODE,
                    burin_tui_protocol::session_set_mode_params(&session_id, "code"),
                    Stage::Mode,
                ),
                Stage::Ready(session_id) => {
                    // A locally cancelled prompt still owns its eventual
                    // terminal receipt. Do not start new work while it can run.
                    if self.cancelled_prompt_receipts.has_pending() {
                        return Ok(());
                    }
                    self.session_id = Some(session_id);
                    self.parent_session_id = None;
                    self.pending_session_reset = None;
                    self.rewind.branches = None;
                    self.clear_session_scoped_product_state();
                    self.runtime.clear_context_token_breakdown();
                    self.runtime.clear_inference_speed();
                    self.reset_harn_timeline_for_active_session();
                    self.refresh_session_control_identity();
                    self.initialize_session_persistence();
                    self.sync_session_inputs(transport).map_err(|error| {
                        format!("Could not prepare the new conversation: {error}")
                    })?;
                    return Ok(());
                }
                _ => return Ok(()),
            };
            match transport.request(method, params) {
                Ok(id) => self.pending_session_reset.as_mut().unwrap().stage = next(session_id, id),
                Err(error) => {
                    self.pending_session_reset.as_mut().unwrap().stage = Stage::Failed;
                    return Err(format!(
                        "Could not start a new conversation. Retry /clear: {error}"
                    ));
                }
            }
            return Ok(());
        }
    }
}
