//! The testable app core (`#1368`): the [`App`] state aggregate, the
//! `RenderEvent → state` mapper, the key → action resolver, and the
//! channel-driven [`run_core`] loop.
//!
//! Everything here is independent of `ratatui::init`/raw terminal I/O: the loop
//! takes a key-event receiver and the engine's frame receiver and drives the
//! stores, calling a `render` callback on change. `main.rs` wires the real
//! crossterm input thread + `DefaultTerminal` to it; tests wire synthetic
//! channels + a `TestBackend` to the same function (see the headless
//! integration test in `tests/`).
//!
//! Event → state mapping:
//! - `agent_message_chunk` -> `begin_streaming` + `set_streaming_text`
//!   (the chunk carries the *cumulative* visible text, so we replace).
//! - `call_progress` (vendor) -> `begin_streaming` + `set_streaming_text`
//!   (incremental `visible_delta` is folded into cumulative visible text first).
//! - `tool_call` / `tool_call_update` -> `TimelineStore` + `record_tool_call`.
//! - `plan` -> status stays running; `Response`/`Error` for the active prompt
//!   id -> finalize the streaming bubble + return to idle (turn complete).
//! - `EngineExited` -> surface a notice + idle.

mod accessibility;
mod actions;
mod app;
mod approval;
mod background_commands;
mod background_update;
mod deferred_command;
mod errors;
mod events;
mod followups;
mod goal_outcome;
mod lane;
mod lane_outbox;
mod lifecycle;
mod metadata_preparation;
mod model_picker;
mod monitor;
mod mouse;
mod overlay_data;
pub(crate) mod plan_workspace;
mod question;
mod restore;
mod review_apply;
mod runtime;
mod session_naming;
mod settings_config;
mod support_report;
mod terminal_input;
mod turn_notices;

pub(crate) use accessibility::commit_accessibility_mode;
pub use actions::{apply_action, approval_request_from_params, resolve_key, Action, EditOp};
pub(crate) use actions::{attach_image_file, edit_file_in_place, retry_unanswered_prompt};
pub(crate) use app::rewind::REWIND_IN_FLIGHT;
pub use app::session_control::SessionControlBinding;
pub(crate) use app::workspace_anchor_method;
pub(crate) use app::PendingCredentialEntry;
#[cfg(test)]
pub(crate) use app::SessionGoalClearState;
pub use app::{
    App, AppHostConfig, ApprovalReplyKind, ComposerMenu, ComposerMenuKind,
    ConversationPersistenceFailureStage, ConversationPersistenceState, FsApplyMode,
    PendingApproval, PendingCommandResponse, PendingCredentialTarget, PendingMcpAuth,
    PendingSteeringMessage, PendingSteeringStatus, PlanMutationResponse, SessionLoadCompletion,
};
pub use background_update::{
    BackgroundUpdate, PendingCheckpointSubmission, PromptCheckpointOutcome, PromptSave,
};
pub use events::apply_render_event;
pub(crate) use events::cancel_turn;
pub use followups::{generate_follow_up_suggestions, FollowUpKind, FollowUpSuggestion};
pub use lane::{sync_lane_mode_projection, LaneState};
pub use lifecycle::{
    run_quit_exit, run_until_force_quit, InterruptOutcome, QuitExit, QuitStoreCleanup,
    QUITTING_NOTICE, QUIT_EXIT_BUDGET,
};
pub use model_picker::{ModelPickerChoice, ModelPickerState};
pub(crate) use mouse::{commit_mouse_capture, MouseCaptureChange};
pub use overlay_data::{
    append_feedback, prompt_history_search_results, skill_catalog, subagent_handoff_from_value,
    subagent_takeover_prompt, transcript_search_results, CatalogPane, CatalogPaneRow, ChannelPane,
    ChannelPaneRow, FeedbackContext, FeedbackPane, OverlayData, PromptHistorySearchPane,
    ReviewPane, SettingsFieldId, SettingsKind, SettingsPane, SettingsRuntimeView, SettingsSection,
    SettingsSurface, SkillCatalog, SkillCatalogEntry, SubagentHandoffPane,
    SubagentNestedHandoffRow, SubagentPane, SubagentPaneRow, SubagentWorkerUpdate,
    SupportReportField, SupportReportKey, SupportReportPane, TranscriptSearchPane,
    TranscriptSearchResults, TranscriptSearchRow, PROMPT_HISTORY_SEARCH_RESULT_LIMIT,
    TRANSCRIPT_SEARCH_RESULT_LIMIT,
};
pub use plan_workspace::{PlanWorkspace, PlanWorkspaceTab};
pub use restore::{active_prompt_from_restore_result, session_id_from_restore_result};
pub(crate) use review_apply::apply_review_decisions;
pub use runtime::{run_core, run_core_with_mode, AppInput};
pub use terminal_input::TerminalInput;

#[cfg(test)]
pub(crate) mod tests;
