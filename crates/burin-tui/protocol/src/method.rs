//! ACP method names handled by Harn.
//!
//! Standard names come from the official ACP schema; this module owns only
//! Harn extensions and the exhaustive client-surface projection.

use agent_client_protocol_schema::v1::{AGENT_METHOD_NAMES, CLIENT_METHOD_NAMES};

pub const INITIALIZE: &str = AGENT_METHOD_NAMES.initialize;
pub const AUTHENTICATE: &str = AGENT_METHOD_NAMES.authenticate;
pub const SESSION_NEW: &str = AGENT_METHOD_NAMES.session_new;
pub const SESSION_LOAD: &str = AGENT_METHOD_NAMES.session_load;
pub const SESSION_RESUME: &str = AGENT_METHOD_NAMES.session_resume;
pub const SESSION_FORK: &str = "session/fork";
pub const SESSION_HISTORY_BOUNDARIES: &str =
    crate::harn_protocol_generated::ACP_DISPATCHED_METHOD_HARN_SESSION_HISTORY_BOUNDARIES;
pub const SESSION_TRUNCATE: &str =
    crate::harn_protocol_generated::ACP_AGENT_METHOD_SESSION_TRUNCATE;
pub const SESSION_SAVE_PROMPT: &str =
    crate::harn_protocol_generated::ACP_AGENT_METHOD_SESSION_SAVE_PROMPT;
pub const SESSION_ROLLBACK: &str = "session/rollback";
pub const SESSION_REDO: &str = "session/redo";
pub const SESSION_SET_MODE: &str = AGENT_METHOD_NAMES.session_set_mode;
pub const SESSION_SET_CONFIG_OPTION: &str = AGENT_METHOD_NAMES.session_set_config_option;
pub const SESSION_SET_BUDGET: &str = "session/set_budget";
pub const SESSION_INPUTS: &str = crate::harn_protocol_generated::ACP_AGENT_METHOD_SESSION_INPUTS;
pub const SESSION_FS_MODE: &str = "session/fs_mode";
pub const SESSION_FS_COMMIT_STAGED: &str = "session/fs_commit_staged";
pub const SESSION_FS_DISCARD_STAGED: &str = "session/fs_discard_staged";
pub const SESSION_RESTORE_TOOL_CALL: &str = "session/restore_tool_call";
/// Turn-boundary file checkpoints: capture, plan, restore, and drop.
pub const SESSION_WORKSPACE_CHECKPOINT: &str =
    crate::harn_protocol_generated::ACP_DISPATCHED_METHOD_SESSION_WORKSPACE_CHECKPOINT;
pub const SESSION_PROMPT: &str = AGENT_METHOD_NAMES.session_prompt;
pub const SESSION_CANCEL: &str = AGENT_METHOD_NAMES.session_cancel;
pub const SESSION_CANCEL_TOOL_CALL: &str = "session/cancel_tool_call";
pub const SESSION_CLOSE: &str = AGENT_METHOD_NAMES.session_close;
pub const SESSION_REMIND: &str = "session/remind";
/// Withdraws one of this client's delivery prompts before Harn inserts it.
pub const CANCEL_REQUEST: &str = crate::harn_protocol_generated::ACP_AGENT_METHOD_CANCEL_REQUEST;
pub const SESSION_PENDING_PROMPTS: &str =
    crate::harn_protocol_generated::ACP_AGENT_METHOD_SESSION_PENDING_PROMPTS;
/// Harn's optimistic, transcript-owned collaborative plan mutation seam.
pub const SESSION_PLAN_DOCUMENT_MUTATE: &str = "session/plan_document/mutate";
pub const SESSION_REVOKE_REMINDER: &str = "session/revoke_reminder";
pub const SESSION_LIST: &str = AGENT_METHOD_NAMES.session_list;
pub const SESSION_UPDATE: &str = CLIENT_METHOD_NAMES.session_update;
pub const SESSION_REQUEST_PERMISSION: &str = CLIENT_METHOD_NAMES.session_request_permission;
pub const AGENT_RESUME: &str = "agent/resume";
pub const HITL_RESPOND: &str = "harn.hitl.respond";
pub const MCP_CATALOG: &str = "mcp/catalog";
pub const MCP_AUTHORIZE: &str = "mcp/authorize";
pub const MCP_OAUTH_CALLBACK: &str = "mcp/oauth_callback";
pub const SESSION_TIMELINE_QUERY: &str = "harn.session_timeline.query";
pub const SESSION_RECAP_QUERY: &str = crate::HARN_SESSION_RECAP_QUERY_METHOD;
pub const HARN_SESSION_VIEW_QUERY: &str = "harn.session_view.query";
pub const SESSION_TIMELINE_SUBSCRIBE: &str = "harn.session_timeline.subscribe";
pub const SESSION_TIMELINE_UNSUBSCRIBE: &str = "harn.session_timeline.unsubscribe";
pub const SESSION_TIMELINE_UPDATE: &str = "harn.session_timeline.update";
pub const HARN_SESSION_WORKSPACE_ROOTS: &str = "harn.session_workspace_roots";
pub const HARN_SESSION_ADD_ROOT: &str = "harn.session_add_root";
pub const HARN_SESSION_REANCHOR: &str = "harn.session_reanchor";

/// harn's vendor-namespaced agent-event notification (`AgentEvent` stream).
/// Carries `params.sessionId` + `params.kind` plus kind-specific fields.
/// See `crates/harn-serve/src/adapters/acp/events.rs::emit_agent_event_ext`.
pub const HARN_AGENT_EVENT: &str = "_harn/agentEvent";
/// Harn's vendor-namespaced provider catalog request.
pub const HARN_PROVIDER_CATALOG: &str = "_harn/providerCatalog";

/// Burin's own frame to the terminal app or the app on the other end of a pipe:
/// a session's `gh` first used the host's GitHub login. It is not in [`ALL`].
pub const GITHUB_LOGIN_USED: &str = "$/githubLoginUsed";
/// Burin's own request to an app on the other end of a pipe: show the GitHub
/// login question and return the chosen option's text, or null.
pub const GITHUB_LOGIN_QUESTION: &str = "burin/githubLoginQuestion";

/// Every method-name const above, in declaration order. Lets the conformance
/// test iterate the whole client surface so a newly-added Harn extension cannot
/// slip in without being checked against Harn's published method vocabulary.
pub const ALL: &[&str] = &[
    INITIALIZE,
    AUTHENTICATE,
    SESSION_NEW,
    SESSION_LOAD,
    SESSION_RESUME,
    SESSION_FORK,
    SESSION_HISTORY_BOUNDARIES,
    SESSION_TRUNCATE,
    SESSION_SAVE_PROMPT,
    SESSION_ROLLBACK,
    SESSION_REDO,
    SESSION_SET_MODE,
    SESSION_SET_CONFIG_OPTION,
    SESSION_SET_BUDGET,
    SESSION_INPUTS,
    SESSION_FS_MODE,
    SESSION_FS_COMMIT_STAGED,
    SESSION_FS_DISCARD_STAGED,
    SESSION_RESTORE_TOOL_CALL,
    SESSION_WORKSPACE_CHECKPOINT,
    SESSION_PROMPT,
    SESSION_CANCEL,
    SESSION_CANCEL_TOOL_CALL,
    SESSION_CLOSE,
    SESSION_REMIND,
    CANCEL_REQUEST,
    SESSION_PENDING_PROMPTS,
    SESSION_PLAN_DOCUMENT_MUTATE,
    SESSION_REVOKE_REMINDER,
    SESSION_LIST,
    SESSION_UPDATE,
    SESSION_REQUEST_PERMISSION,
    AGENT_RESUME,
    HITL_RESPOND,
    MCP_CATALOG,
    MCP_AUTHORIZE,
    MCP_OAUTH_CALLBACK,
    SESSION_TIMELINE_QUERY,
    SESSION_RECAP_QUERY,
    HARN_SESSION_VIEW_QUERY,
    SESSION_TIMELINE_SUBSCRIBE,
    SESSION_TIMELINE_UNSUBSCRIBE,
    SESSION_TIMELINE_UPDATE,
    HARN_SESSION_WORKSPACE_ROOTS,
    HARN_SESSION_ADD_ROOT,
    HARN_SESSION_REANCHOR,
    HARN_AGENT_EVENT,
    HARN_PROVIDER_CATALOG,
];
