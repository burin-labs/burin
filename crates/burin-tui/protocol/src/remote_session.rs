use agent_client_protocol_schema::v1 as acp;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::acp_value;

/// Params for creating a new ACP session rooted at `cwd`.
pub fn session_new_params(cwd: &str) -> Value {
    acp_value(&acp::NewSessionRequest::new(cwd))
}

/// `session/load` restores a known ACP session and replays persisted updates.
pub fn session_load_params(session_id: &str, cwd: &str) -> Value {
    acp_value(&acp::LoadSessionRequest::new(session_id.to_string(), cwd))
}

/// Whether the initialized Harn runtime advertises canonical ACP session load.
pub fn load_session_supported(initialize_result: &Value) -> bool {
    serde_json::from_value::<acp::InitializeResponse>(initialize_result.clone())
        .is_ok_and(|response| response.agent_capabilities.load_session)
}

/// Role requested when attaching another client to an existing served session.
///
/// This is a Harn ACP extension rather than part of the upstream ACP v1 load
/// request. Keeping it typed here prevents controller clients from hand-writing
/// a role string beside the otherwise canonical `session/load` builder.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionAttachRole {
    HostOwner,
    Controller,
    Observer,
}

/// `session/load` params extended with Harn's typed multi-client attach role.
pub fn session_attach_params(session_id: &str, cwd: &str, role: SessionAttachRole) -> Value {
    let mut params = session_load_params(session_id, cwd);
    params["role"] = serde_json::to_value(role).expect("session attach role must serialize");
    params
}

pub const SESSION_GOAL_OBSERVATION_SCHEMA: &str = "burin.session_goal_observation.v1";

/// Value-free observation of the active goal from inside the live Harn runtime.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionGoalObservation {
    pub schema: String,
    pub kind: String,
    pub phase: String,
    pub objective_digest: String,
    pub generation: u64,
}
