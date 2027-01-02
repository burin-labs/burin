
pub const ACP_AGENT_METHOD_INITIALIZE: &str = "initialize";
pub const ACP_AGENT_METHOD_CANCEL_REQUEST: &str = "$/cancel_request";
pub const ACP_AGENT_METHOD_SESSION_INJECT_HOST_EVENT: &str = "session/inject_host_event";
pub const ACP_AGENT_METHOD_SESSION_NEW: &str = "session/new";
pub const ACP_AGENT_METHOD_SESSION_INPUTS: &str = "session/inputs";
pub const ACP_AGENT_METHOD_SESSION_LOAD: &str = "session/load";
pub const ACP_AGENT_METHOD_SESSION_RESUME: &str = "session/resume";
pub const ACP_AGENT_METHOD_SESSION_PROMPT: &str = "session/prompt";
pub const ACP_AGENT_METHOD_SESSION_SAVE_PROMPT: &str = "session/save_prompt";
pub const ACP_AGENT_METHOD_SESSION_PENDING_PROMPTS: &str = "session/pending_prompts";
pub const ACP_AGENT_METHOD_SESSION_TRUNCATE: &str = "session/truncate";
pub const ACP_AGENT_METHOD_SESSION_ROLLBACK: &str = "session/rollback";
pub const ACP_AGENT_METHOD_SESSION_REDO: &str = "session/redo";
pub const ACP_AGENT_METHOD_SESSION_REMIND: &str = "session/remind";
pub const ACP_AGENT_METHOD_SESSION_REVOKE_REMINDER: &str = "session/revoke_reminder";
pub const ACP_AGENT_METHOD_SESSION_CANCEL_TOOL_CALL: &str = "session/cancel_tool_call";
pub const ACP_AGENT_METHOD_SESSION_CLOSE: &str = "session/close";
pub const ACP_AGENT_METHOD_SESSION_STOP: &str = "session/stop";

/// Stable host-facing ACP agent methods (matches the TypeScript/Swift/Python/Go bindings).
pub const ACP_AGENT_METHODS: &[&str] = &[
    "initialize",
    "$/cancel_request",
    "session/inject_host_event",
    "session/new",
    "session/inputs",
    "session/load",
    "session/resume",
    "session/prompt",
    "session/save_prompt",
    "session/pending_prompts",
    "session/truncate",
    "session/rollback",
    "session/redo",
    "session/remind",
    "session/revoke_reminder",
    "session/cancel_tool_call",
    "session/close",
    "session/stop",
];

pub const ACP_DISPATCHED_METHOD_INITIALIZE: &str = "initialize";
pub const ACP_DISPATCHED_METHOD_AUTHENTICATE: &str = "authenticate";
pub const ACP_DISPATCHED_METHOD_HARN_PROVIDERCATALOG: &str = "_harn/providerCatalog";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_RECAP_QUERY: &str = "harn.session_recap.query";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_TIMELINE_QUERY: &str = "harn.session_timeline.query";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_VIEW_QUERY: &str = "harn.session_view.query";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_HISTORY_BOUNDARIES: &str =
    "harn.session_history.boundaries";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_TIMELINE_SUBSCRIBE: &str =
    "harn.session_timeline.subscribe";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_TIMELINE_UNSUBSCRIBE: &str =
    "harn.session_timeline.unsubscribe";
pub const ACP_DISPATCHED_METHOD_SESSION_NEW: &str = "session/new";
pub const ACP_DISPATCHED_METHOD_SESSION_INPUTS: &str = "session/inputs";
pub const ACP_DISPATCHED_METHOD_SESSION_LOAD: &str = "session/load";
pub const ACP_DISPATCHED_METHOD_SESSION_ATTACH: &str = "session/attach";
pub const ACP_DISPATCHED_METHOD_SESSION_DETACH: &str = "session/detach";
pub const ACP_DISPATCHED_METHOD_SESSION_HEARTBEAT: &str = "session/heartbeat";
pub const ACP_DISPATCHED_METHOD_SESSION_LIVE_CLIENTS: &str = "session/live_clients";
pub const ACP_DISPATCHED_METHOD_SESSION_TAKEOVER: &str = "session/takeover";
pub const ACP_DISPATCHED_METHOD_SESSION_RESUME: &str = "session/resume";
pub const ACP_DISPATCHED_METHOD_SESSION_FORK: &str = "session/fork";
pub const ACP_DISPATCHED_METHOD_SESSION_TRUNCATE: &str = "session/truncate";
pub const ACP_DISPATCHED_METHOD_SESSION_ROLLBACK: &str = "session/rollback";
pub const ACP_DISPATCHED_METHOD_SESSION_REDO: &str = "session/redo";
pub const ACP_DISPATCHED_METHOD_SESSION_SET_MODE: &str = "session/set_mode";
pub const ACP_DISPATCHED_METHOD_SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
pub const ACP_DISPATCHED_METHOD_SESSION_PLAN_DOCUMENT_MUTATE: &str = "session/plan_document/mutate";
pub const ACP_DISPATCHED_METHOD_SESSION_FS_MODE: &str = "session/fs_mode";
pub const ACP_DISPATCHED_METHOD_SESSION_FS_COMMIT_STAGED: &str = "session/fs_commit_staged";
pub const ACP_DISPATCHED_METHOD_SESSION_FS_DISCARD_STAGED: &str = "session/fs_discard_staged";
pub const ACP_DISPATCHED_METHOD_SESSION_RESTORE_TOOL_CALL: &str = "session/restore_tool_call";
pub const ACP_DISPATCHED_METHOD_SESSION_WORKSPACE_CHECKPOINT: &str = "session/workspace_checkpoint";
pub const ACP_DISPATCHED_METHOD_SESSION_PROMPT: &str = "session/prompt";
pub const ACP_DISPATCHED_METHOD_SESSION_SAVE_PROMPT: &str = "session/save_prompt";
pub const ACP_DISPATCHED_METHOD_SESSION_CANCEL: &str = "session/cancel";
pub const ACP_DISPATCHED_METHOD_SESSION_CANCEL_TOOL_CALL: &str = "session/cancel_tool_call";
pub const ACP_DISPATCHED_METHOD_SESSION_CLOSE: &str = "session/close";
pub const ACP_DISPATCHED_METHOD_SESSION_STOP: &str = "session/stop";
pub const ACP_DISPATCHED_METHOD_SESSION_INJECT_HOST_EVENT: &str = "session/inject_host_event";
pub const ACP_DISPATCHED_METHOD_SESSION_REMIND: &str = "session/remind";
pub const ACP_DISPATCHED_METHOD_SESSION_PENDING_PROMPTS: &str = "session/pending_prompts";
pub const ACP_DISPATCHED_METHOD_SESSION_REVOKE_REMINDER: &str = "session/revoke_reminder";
pub const ACP_DISPATCHED_METHOD_SESSION_LIST: &str = "session/list";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_WORKSPACE_ROOTS: &str = "harn.session_workspace_roots";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_ADD_ROOT: &str = "harn.session_add_root";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_REANCHOR: &str = "harn.session_reanchor";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_ROLLBACK: &str = "harn.session_rollback";
pub const ACP_DISPATCHED_METHOD_HARN_SESSION_REDO: &str = "harn.session_redo";
pub const ACP_DISPATCHED_METHOD_AGENT_RESUME: &str = "agent/resume";
pub const ACP_DISPATCHED_METHOD_HARN_HITL_RESPOND: &str = "harn.hitl.respond";
pub const ACP_DISPATCHED_METHOD_WORKFLOW_SIGNAL: &str = "workflow/signal";
pub const ACP_DISPATCHED_METHOD_HARN_WORKFLOW_SIGNAL: &str = "harn.workflow.signal";
pub const ACP_DISPATCHED_METHOD_WORKFLOW_QUERY: &str = "workflow/query";
pub const ACP_DISPATCHED_METHOD_HARN_WORKFLOW_QUERY: &str = "harn.workflow.query";
pub const ACP_DISPATCHED_METHOD_WORKFLOW_UPDATE: &str = "workflow/update";
pub const ACP_DISPATCHED_METHOD_HARN_WORKFLOW_UPDATE: &str = "harn.workflow.update";
pub const ACP_DISPATCHED_METHOD_WORKFLOW_PAUSE: &str = "workflow/pause";
pub const ACP_DISPATCHED_METHOD_HARN_WORKFLOW_PAUSE: &str = "harn.workflow.pause";
pub const ACP_DISPATCHED_METHOD_WORKFLOW_RESUME: &str = "workflow/resume";
pub const ACP_DISPATCHED_METHOD_HARN_WORKFLOW_RESUME: &str = "harn.workflow.resume";
pub const ACP_DISPATCHED_METHOD_MCP_CATALOG: &str = "mcp/catalog";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_CATALOG: &str = "harn.mcp.catalog";
pub const ACP_DISPATCHED_METHOD_MCP_STATUS: &str = "mcp/status";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_STATUS: &str = "harn.mcp.status";
pub const ACP_DISPATCHED_METHOD_MCP_AUTHORIZE: &str = "mcp/authorize";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_AUTHORIZE: &str = "harn.mcp.authorize";
pub const ACP_DISPATCHED_METHOD_MCP_AUTHORIZE_BATCH: &str = "mcp/authorize_batch";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_AUTHORIZE_BATCH: &str = "harn.mcp.authorize_batch";
pub const ACP_DISPATCHED_METHOD_MCP_OAUTH_CALLBACK: &str = "mcp/oauth_callback";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_OAUTH_CALLBACK: &str = "harn.mcp.oauth_callback";
pub const ACP_DISPATCHED_METHOD_MCP_IMPORT_TOKEN: &str = "mcp/import_token";
pub const ACP_DISPATCHED_METHOD_HARN_MCP_IMPORT_TOKEN: &str = "harn.mcp.import_token";

/// Every JSON-RPC method the ACP adapter actually dispatches, including workspace-management, workflow-control, and HITL methods. Reconciled against the `match` arms in `harn-serve`'s ACP adapter.
pub const ACP_DISPATCHED_METHODS: &[&str] = &[
    "initialize",
    "authenticate",
    "_harn/providerCatalog",
    "harn.session_recap.query",
    "harn.session_timeline.query",
    "harn.session_view.query",
    "harn.session_history.boundaries",
    "harn.session_timeline.subscribe",
    "harn.session_timeline.unsubscribe",
    "session/new",
    "session/inputs",
    "session/load",
    "session/attach",
    "session/detach",
    "session/heartbeat",
    "session/live_clients",
    "session/takeover",
    "session/resume",
    "session/fork",
    "session/truncate",
    "session/rollback",
    "session/redo",
    "session/set_mode",
    "session/set_config_option",
    "session/plan_document/mutate",
    "session/fs_mode",
    "session/fs_commit_staged",
    "session/fs_discard_staged",
    "session/restore_tool_call",
    "session/workspace_checkpoint",
    "session/prompt",
    "session/save_prompt",
    "session/cancel",
    "session/cancel_tool_call",
    "session/close",
    "session/stop",
    "session/inject_host_event",
    "session/remind",
    "session/pending_prompts",
    "session/revoke_reminder",
    "session/list",
    "harn.session_workspace_roots",
    "harn.session_add_root",
    "harn.session_reanchor",
    "harn.session_rollback",
    "harn.session_redo",
    "agent/resume",
    "harn.hitl.respond",
    "workflow/signal",
    "harn.workflow.signal",
    "workflow/query",
    "harn.workflow.query",
    "workflow/update",
    "harn.workflow.update",
    "workflow/pause",
    "harn.workflow.pause",
    "workflow/resume",
    "harn.workflow.resume",
    "mcp/catalog",
    "harn.mcp.catalog",
    "mcp/status",
    "harn.mcp.status",
    "mcp/authorize",
    "harn.mcp.authorize",
    "mcp/authorize_batch",
    "harn.mcp.authorize_batch",
    "mcp/oauth_callback",
    "harn.mcp.oauth_callback",
    "mcp/import_token",
    "harn.mcp.import_token",
];

pub const ACP_TRANSPORT_CONTROL_METHOD_SESSION_SET_BUDGET: &str = "session/set_budget";

/// ACP control frames consumed by the transport before regular adapter dispatch.
pub const ACP_TRANSPORT_CONTROL_METHODS: &[&str] = &["session/set_budget"];

pub const ACP_HANDLED_METHOD_SESSION_SET_BUDGET: &str = "session/set_budget";
pub const ACP_HANDLED_METHOD_INITIALIZE: &str = "initialize";
pub const ACP_HANDLED_METHOD_AUTHENTICATE: &str = "authenticate";
pub const ACP_HANDLED_METHOD_HARN_PROVIDERCATALOG: &str = "_harn/providerCatalog";
pub const ACP_HANDLED_METHOD_HARN_SESSION_RECAP_QUERY: &str = "harn.session_recap.query";
pub const ACP_HANDLED_METHOD_HARN_SESSION_TIMELINE_QUERY: &str = "harn.session_timeline.query";
pub const ACP_HANDLED_METHOD_HARN_SESSION_VIEW_QUERY: &str = "harn.session_view.query";
pub const ACP_HANDLED_METHOD_HARN_SESSION_HISTORY_BOUNDARIES: &str =
    "harn.session_history.boundaries";
pub const ACP_HANDLED_METHOD_HARN_SESSION_TIMELINE_SUBSCRIBE: &str =
    "harn.session_timeline.subscribe";
pub const ACP_HANDLED_METHOD_HARN_SESSION_TIMELINE_UNSUBSCRIBE: &str =
    "harn.session_timeline.unsubscribe";
pub const ACP_HANDLED_METHOD_SESSION_NEW: &str = "session/new";
pub const ACP_HANDLED_METHOD_SESSION_INPUTS: &str = "session/inputs";
pub const ACP_HANDLED_METHOD_SESSION_LOAD: &str = "session/load";
pub const ACP_HANDLED_METHOD_SESSION_ATTACH: &str = "session/attach";
pub const ACP_HANDLED_METHOD_SESSION_DETACH: &str = "session/detach";
pub const ACP_HANDLED_METHOD_SESSION_HEARTBEAT: &str = "session/heartbeat";
pub const ACP_HANDLED_METHOD_SESSION_LIVE_CLIENTS: &str = "session/live_clients";
pub const ACP_HANDLED_METHOD_SESSION_TAKEOVER: &str = "session/takeover";
pub const ACP_HANDLED_METHOD_SESSION_RESUME: &str = "session/resume";
pub const ACP_HANDLED_METHOD_SESSION_FORK: &str = "session/fork";
pub const ACP_HANDLED_METHOD_SESSION_TRUNCATE: &str = "session/truncate";
pub const ACP_HANDLED_METHOD_SESSION_ROLLBACK: &str = "session/rollback";
pub const ACP_HANDLED_METHOD_SESSION_REDO: &str = "session/redo";
pub const ACP_HANDLED_METHOD_SESSION_SET_MODE: &str = "session/set_mode";
pub const ACP_HANDLED_METHOD_SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
pub const ACP_HANDLED_METHOD_SESSION_PLAN_DOCUMENT_MUTATE: &str = "session/plan_document/mutate";
pub const ACP_HANDLED_METHOD_SESSION_FS_MODE: &str = "session/fs_mode";
pub const ACP_HANDLED_METHOD_SESSION_FS_COMMIT_STAGED: &str = "session/fs_commit_staged";
pub const ACP_HANDLED_METHOD_SESSION_FS_DISCARD_STAGED: &str = "session/fs_discard_staged";
pub const ACP_HANDLED_METHOD_SESSION_RESTORE_TOOL_CALL: &str = "session/restore_tool_call";
pub const ACP_HANDLED_METHOD_SESSION_WORKSPACE_CHECKPOINT: &str = "session/workspace_checkpoint";
pub const ACP_HANDLED_METHOD_SESSION_PROMPT: &str = "session/prompt";
pub const ACP_HANDLED_METHOD_SESSION_SAVE_PROMPT: &str = "session/save_prompt";
pub const ACP_HANDLED_METHOD_SESSION_CANCEL: &str = "session/cancel";
pub const ACP_HANDLED_METHOD_SESSION_CANCEL_TOOL_CALL: &str = "session/cancel_tool_call";
pub const ACP_HANDLED_METHOD_SESSION_CLOSE: &str = "session/close";
pub const ACP_HANDLED_METHOD_SESSION_STOP: &str = "session/stop";
pub const ACP_HANDLED_METHOD_SESSION_INJECT_HOST_EVENT: &str = "session/inject_host_event";
pub const ACP_HANDLED_METHOD_SESSION_REMIND: &str = "session/remind";
pub const ACP_HANDLED_METHOD_SESSION_PENDING_PROMPTS: &str = "session/pending_prompts";
pub const ACP_HANDLED_METHOD_SESSION_REVOKE_REMINDER: &str = "session/revoke_reminder";
pub const ACP_HANDLED_METHOD_SESSION_LIST: &str = "session/list";
pub const ACP_HANDLED_METHOD_HARN_SESSION_WORKSPACE_ROOTS: &str = "harn.session_workspace_roots";
pub const ACP_HANDLED_METHOD_HARN_SESSION_ADD_ROOT: &str = "harn.session_add_root";
pub const ACP_HANDLED_METHOD_HARN_SESSION_REANCHOR: &str = "harn.session_reanchor";
pub const ACP_HANDLED_METHOD_HARN_SESSION_ROLLBACK: &str = "harn.session_rollback";
pub const ACP_HANDLED_METHOD_HARN_SESSION_REDO: &str = "harn.session_redo";
pub const ACP_HANDLED_METHOD_AGENT_RESUME: &str = "agent/resume";
pub const ACP_HANDLED_METHOD_HARN_HITL_RESPOND: &str = "harn.hitl.respond";
pub const ACP_HANDLED_METHOD_WORKFLOW_SIGNAL: &str = "workflow/signal";
pub const ACP_HANDLED_METHOD_HARN_WORKFLOW_SIGNAL: &str = "harn.workflow.signal";
pub const ACP_HANDLED_METHOD_WORKFLOW_QUERY: &str = "workflow/query";
pub const ACP_HANDLED_METHOD_HARN_WORKFLOW_QUERY: &str = "harn.workflow.query";
pub const ACP_HANDLED_METHOD_WORKFLOW_UPDATE: &str = "workflow/update";
pub const ACP_HANDLED_METHOD_HARN_WORKFLOW_UPDATE: &str = "harn.workflow.update";
pub const ACP_HANDLED_METHOD_WORKFLOW_PAUSE: &str = "workflow/pause";
pub const ACP_HANDLED_METHOD_HARN_WORKFLOW_PAUSE: &str = "harn.workflow.pause";
pub const ACP_HANDLED_METHOD_WORKFLOW_RESUME: &str = "workflow/resume";
pub const ACP_HANDLED_METHOD_HARN_WORKFLOW_RESUME: &str = "harn.workflow.resume";
pub const ACP_HANDLED_METHOD_MCP_CATALOG: &str = "mcp/catalog";
pub const ACP_HANDLED_METHOD_HARN_MCP_CATALOG: &str = "harn.mcp.catalog";
pub const ACP_HANDLED_METHOD_MCP_STATUS: &str = "mcp/status";
pub const ACP_HANDLED_METHOD_HARN_MCP_STATUS: &str = "harn.mcp.status";
pub const ACP_HANDLED_METHOD_MCP_AUTHORIZE: &str = "mcp/authorize";
pub const ACP_HANDLED_METHOD_HARN_MCP_AUTHORIZE: &str = "harn.mcp.authorize";
pub const ACP_HANDLED_METHOD_MCP_AUTHORIZE_BATCH: &str = "mcp/authorize_batch";
pub const ACP_HANDLED_METHOD_HARN_MCP_AUTHORIZE_BATCH: &str = "harn.mcp.authorize_batch";
pub const ACP_HANDLED_METHOD_MCP_OAUTH_CALLBACK: &str = "mcp/oauth_callback";
pub const ACP_HANDLED_METHOD_HARN_MCP_OAUTH_CALLBACK: &str = "harn.mcp.oauth_callback";
pub const ACP_HANDLED_METHOD_MCP_IMPORT_TOKEN: &str = "mcp/import_token";
pub const ACP_HANDLED_METHOD_HARN_MCP_IMPORT_TOKEN: &str = "harn.mcp.import_token";

/// Every inbound ACP method Harn handles, whether by transport preemption or regular adapter dispatch.
pub const ACP_HANDLED_METHODS: &[&str] = &[
    "session/set_budget",
    "initialize",
    "authenticate",
    "_harn/providerCatalog",
    "harn.session_recap.query",
    "harn.session_timeline.query",
    "harn.session_view.query",
    "harn.session_history.boundaries",
    "harn.session_timeline.subscribe",
    "harn.session_timeline.unsubscribe",
    "session/new",
    "session/inputs",
    "session/load",
    "session/attach",
    "session/detach",
    "session/heartbeat",
    "session/live_clients",
    "session/takeover",
    "session/resume",
    "session/fork",
    "session/truncate",
    "session/rollback",
    "session/redo",
    "session/set_mode",
    "session/set_config_option",
    "session/plan_document/mutate",
    "session/fs_mode",
    "session/fs_commit_staged",
    "session/fs_discard_staged",
    "session/restore_tool_call",
    "session/workspace_checkpoint",
    "session/prompt",
    "session/save_prompt",
    "session/cancel",
    "session/cancel_tool_call",
    "session/close",
    "session/stop",
    "session/inject_host_event",
    "session/remind",
    "session/pending_prompts",
    "session/revoke_reminder",
    "session/list",
    "harn.session_workspace_roots",
    "harn.session_add_root",
    "harn.session_reanchor",
    "harn.session_rollback",
    "harn.session_redo",
    "agent/resume",
    "harn.hitl.respond",
    "workflow/signal",
    "harn.workflow.signal",
    "workflow/query",
    "harn.workflow.query",
    "workflow/update",
    "harn.workflow.update",
    "workflow/pause",
    "harn.workflow.pause",
    "workflow/resume",
    "harn.workflow.resume",
    "mcp/catalog",
    "harn.mcp.catalog",
    "mcp/status",
    "harn.mcp.status",
    "mcp/authorize",
    "harn.mcp.authorize",
    "mcp/authorize_batch",
    "harn.mcp.authorize_batch",
    "mcp/oauth_callback",
    "harn.mcp.oauth_callback",
    "mcp/import_token",
    "harn.mcp.import_token",
];

pub const ACP_CLIENT_METHOD_FS_READ_TEXT_FILE: &str = "fs/read_text_file";
pub const ACP_CLIENT_METHOD_FS_WRITE_TEXT_FILE: &str = "fs/write_text_file";
pub const ACP_CLIENT_METHOD_TERMINAL_CREATE: &str = "terminal/create";
pub const ACP_CLIENT_METHOD_TERMINAL_OUTPUT: &str = "terminal/output";
pub const ACP_CLIENT_METHOD_TERMINAL_RELEASE: &str = "terminal/release";
pub const ACP_CLIENT_METHOD_TERMINAL_WAIT_FOR_EXIT: &str = "terminal/wait_for_exit";
pub const ACP_CLIENT_METHOD_TERMINAL_KILL: &str = "terminal/kill";
pub const ACP_CLIENT_METHOD_SESSION_REQUEST_PERMISSION: &str = "session/request_permission";
pub const ACP_CLIENT_METHOD_ELICITATION_CREATE: &str = "elicitation/create";

/// ACP client methods the agent calls back into the host for.
pub const ACP_CLIENT_METHODS: &[&str] = &[
    "fs/read_text_file",
    "fs/write_text_file",
    "terminal/create",
    "terminal/output",
    "terminal/release",
    "terminal/wait_for_exit",
    "terminal/kill",
    "session/request_permission",
    "elicitation/create",
];

pub const HARN_SESSION_TIMELINE_METHOD_HARN_SESSION_TIMELINE_QUERY: &str =
    "harn.session_timeline.query";
pub const HARN_SESSION_TIMELINE_METHOD_HARN_SESSION_TIMELINE_SUBSCRIBE: &str =
    "harn.session_timeline.subscribe";
pub const HARN_SESSION_TIMELINE_METHOD_HARN_SESSION_TIMELINE_UNSUBSCRIBE: &str =
    "harn.session_timeline.unsubscribe";
pub const HARN_SESSION_TIMELINE_METHOD_HARN_SESSION_TIMELINE_UPDATE: &str =
    "harn.session_timeline.update";

/// Session-timeline extension methods Harn accepts or emits.
pub const HARN_SESSION_TIMELINE_METHODS: &[&str] = &[
    "harn.session_timeline.query",
    "harn.session_timeline.subscribe",
    "harn.session_timeline.unsubscribe",
    "harn.session_timeline.update",
];

pub const ACP_AGENT_NOTIFICATION_SESSION_MESSAGE: &str = "session/message";
pub const ACP_AGENT_NOTIFICATION_SESSION_UPDATE: &str = "session/update";
pub const ACP_AGENT_NOTIFICATION_TERMINAL_OUTPUT: &str = "terminal/output";
pub const ACP_AGENT_NOTIFICATION_ELICITATION_COMPLETE: &str = "elicitation/complete";
pub const ACP_AGENT_NOTIFICATION_CANCEL_REQUEST: &str = "$/cancel_request";

/// ACP notifications the agent emits to the host.
pub const ACP_AGENT_NOTIFICATIONS: &[&str] = &[
    "session/message",
    "session/update",
    "terminal/output",
    "elicitation/complete",
    "$/cancel_request",
];

pub const ACP_SESSION_UPDATE_USER_MESSAGE: &str = "user_message";
pub const ACP_SESSION_UPDATE_USER_MESSAGE_CHUNK: &str = "user_message_chunk";
pub const ACP_SESSION_UPDATE_AGENT_MESSAGE_CHUNK: &str = "agent_message_chunk";
pub const ACP_SESSION_UPDATE_AGENT_THOUGHT_CHUNK: &str = "agent_thought_chunk";
pub const ACP_SESSION_UPDATE_TOOL_CALL: &str = "tool_call";
pub const ACP_SESSION_UPDATE_TOOL_CALL_UPDATE: &str = "tool_call_update";
pub const ACP_SESSION_UPDATE_PLAN: &str = "plan";
pub const ACP_SESSION_UPDATE_AVAILABLE_COMMANDS_UPDATE: &str = "available_commands_update";
pub const ACP_SESSION_UPDATE_CURRENT_MODE_UPDATE: &str = "current_mode_update";
pub const ACP_SESSION_UPDATE_CONFIG_OPTION_UPDATE: &str = "config_option_update";
pub const ACP_SESSION_UPDATE_SESSION_INFO_UPDATE: &str = "session_info_update";
pub const ACP_SESSION_UPDATE_USAGE_UPDATE: &str = "usage_update";
pub const ACP_SESSION_UPDATE_NOTICE: &str = "notice";
pub const ACP_SESSION_UPDATE_COMPACTION_UPDATE: &str = "compaction_update";
pub const ACP_SESSION_UPDATE_COMPACTION_SUMMARY_CHUNK: &str = "compaction_summary_chunk";
pub const ACP_SESSION_UPDATE_SESSION_REDO: &str = "session_redo";
pub const ACP_SESSION_UPDATE_SESSION_ROLLBACK: &str = "session_rollback";
pub const ACP_SESSION_UPDATE_SESSION_TRUNCATED: &str = "session_truncated";
pub const ACP_SESSION_UPDATE_ARTIFACT: &str = "artifact";
pub const ACP_SESSION_UPDATE_FS_WATCH: &str = "fs_watch";
pub const ACP_SESSION_UPDATE_HANDOFF: &str = "handoff";
pub const ACP_SESSION_UPDATE_HITL_REQUEST: &str = "hitl_request";
pub const ACP_SESSION_UPDATE_HITL_RESOLVED: &str = "hitl_resolved";
pub const ACP_SESSION_UPDATE_INFERENCE_SPEED: &str = "inference_speed";
pub const ACP_SESSION_UPDATE_LIVE_SESSION_CLIENT: &str = "live_session_client";
pub const ACP_SESSION_UPDATE_LOG: &str = "log";
pub const ACP_SESSION_UPDATE_PROGRESS: &str = "progress";
pub const ACP_SESSION_UPDATE_REMINDER_EMITTED: &str = "reminder_emitted";
pub const ACP_SESSION_UPDATE_SKILL_ACTIVATED: &str = "skill_activated";
pub const ACP_SESSION_UPDATE_SKILL_DEACTIVATED: &str = "skill_deactivated";
pub const ACP_SESSION_UPDATE_SKILL_NARROW: &str = "skill_narrow";
pub const ACP_SESSION_UPDATE_SKILL_SCOPE_TOOLS: &str = "skill_scope_tools";
pub const ACP_SESSION_UPDATE_STANCE_TRANSITION: &str = "stance_transition";
pub const ACP_SESSION_UPDATE_STATE_UPDATE: &str = "state_update";
pub const ACP_SESSION_UPDATE_TOOL_SEARCH_QUERY: &str = "tool_search_query";
pub const ACP_SESSION_UPDATE_TOOL_SEARCH_RESULT: &str = "tool_search_result";
pub const ACP_SESSION_UPDATE_TRANSCRIPT_COMPACTED: &str = "transcript_compacted";
pub const ACP_SESSION_UPDATE_TRANSCRIPT_PROJECTED: &str = "transcript_projected";
pub const ACP_SESSION_UPDATE_WORKER_UPDATE: &str = "worker_update";

/// Every `session/update` discriminator Harn emits (canonical ACP variants plus Harn extensions), the union the Swift binding exposes as `acpSessionUpdateExtensions` merged with the base ACP set.
pub const ACP_SESSION_UPDATES: &[&str] = &[
    "user_message",
    "user_message_chunk",
    "agent_message_chunk",
    "agent_thought_chunk",
    "tool_call",
    "tool_call_update",
    "plan",
    "available_commands_update",
    "current_mode_update",
    "config_option_update",
    "session_info_update",
    "usage_update",
    "notice",
    "compaction_update",
    "compaction_summary_chunk",
    "session_redo",
    "session_rollback",
    "session_truncated",
    "artifact",
    "fs_watch",
    "handoff",
    "hitl_request",
    "hitl_resolved",
    "inference_speed",
    "live_session_client",
    "log",
    "progress",
    "reminder_emitted",
    "skill_activated",
    "skill_deactivated",
    "skill_narrow",
    "skill_scope_tools",
    "stance_transition",
    "state_update",
    "tool_search_query",
    "tool_search_result",
    "transcript_compacted",
    "transcript_projected",
    "worker_update",
];

pub const HARN_ACP_SESSION_UPDATE_EXTENSION_ARTIFACT: &str = "artifact";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_AVAILABLE_COMMANDS_UPDATE: &str =
    "available_commands_update";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_FS_WATCH: &str = "fs_watch";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_HANDOFF: &str = "handoff";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_HITL_REQUEST: &str = "hitl_request";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_HITL_RESOLVED: &str = "hitl_resolved";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_INFERENCE_SPEED: &str = "inference_speed";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_LIVE_SESSION_CLIENT: &str = "live_session_client";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_LOG: &str = "log";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_PROGRESS: &str = "progress";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_REMINDER_EMITTED: &str = "reminder_emitted";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_SKILL_ACTIVATED: &str = "skill_activated";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_SKILL_DEACTIVATED: &str = "skill_deactivated";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_SKILL_NARROW: &str = "skill_narrow";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_SKILL_SCOPE_TOOLS: &str = "skill_scope_tools";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_STANCE_TRANSITION: &str = "stance_transition";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_STATE_UPDATE: &str = "state_update";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_TOOL_SEARCH_QUERY: &str = "tool_search_query";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_TOOL_SEARCH_RESULT: &str = "tool_search_result";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_TRANSCRIPT_COMPACTED: &str = "transcript_compacted";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_TRANSCRIPT_PROJECTED: &str = "transcript_projected";
pub const HARN_ACP_SESSION_UPDATE_EXTENSION_WORKER_UPDATE: &str = "worker_update";

/// Harn-specific `session/update` discriminators beyond the canonical ACP set (the values Swift publishes as `acpSessionUpdateExtensions`).
pub const HARN_ACP_SESSION_UPDATE_EXTENSIONS: &[&str] = &[
    "artifact",
    "available_commands_update",
    "fs_watch",
    "handoff",
    "hitl_request",
    "hitl_resolved",
    "inference_speed",
    "live_session_client",
    "log",
    "progress",
    "reminder_emitted",
    "skill_activated",
    "skill_deactivated",
    "skill_narrow",
    "skill_scope_tools",
    "stance_transition",
    "state_update",
    "tool_search_query",
    "tool_search_result",
    "transcript_compacted",
    "transcript_projected",
    "worker_update",
];

pub const HARN_AGENT_EVENT_KIND_AGENT_LOOP_STALL_WARNING: &str = "agent_loop_stall_warning";
pub const HARN_AGENT_EVENT_KIND_ANCHOR_CHANGED: &str = "anchor_changed";
pub const HARN_AGENT_EVENT_KIND_BOUNDARY_FAILURE: &str = "boundary_failure";
pub const HARN_AGENT_EVENT_KIND_BUDGET_CIRCUIT_BREAKER: &str = "budget_circuit_breaker";
pub const HARN_AGENT_EVENT_KIND_BUDGET_EXHAUSTED: &str = "budget_exhausted";
pub const HARN_AGENT_EVENT_KIND_CACHE_HIT: &str = "cache_hit";
pub const HARN_AGENT_EVENT_KIND_CACHE_MISS: &str = "cache_miss";
pub const HARN_AGENT_EVENT_KIND_CAPABILITY_GAP: &str = "capability_gap";
pub const HARN_AGENT_EVENT_KIND_CODE_LIBRARIAN_QUERY_NL_FALLBACK: &str =
    "code_librarian_query_nl_fallback";
pub const HARN_AGENT_EVENT_KIND_COMPOSITION_CHILD_CALL: &str = "composition_child_call";
pub const HARN_AGENT_EVENT_KIND_COMPOSITION_CHILD_RESULT: &str = "composition_child_result";
pub const HARN_AGENT_EVENT_KIND_COMPOSITION_ERROR: &str = "composition_error";
pub const HARN_AGENT_EVENT_KIND_COMPOSITION_FINISH: &str = "composition_finish";
pub const HARN_AGENT_EVENT_KIND_COMPOSITION_START: &str = "composition_start";
pub const HARN_AGENT_EVENT_KIND_CONTROL_OUTCOME: &str = "control_outcome";
pub const HARN_AGENT_EVENT_KIND_DAEMON_WATCHDOG_TRIPPED: &str = "daemon_watchdog_tripped";
pub const HARN_AGENT_EVENT_KIND_FEEDBACK_INJECTED: &str = "feedback_injected";
pub const HARN_AGENT_EVENT_KIND_FINAL_WRAPUP: &str = "final_wrapup";
pub const HARN_AGENT_EVENT_KIND_HOST_ATTACHMENT: &str = "host_attachment";
pub const HARN_AGENT_EVENT_KIND_HOST_TOOL_RESULT: &str = "host_tool_result";
pub const HARN_AGENT_EVENT_KIND_ITERATION_END: &str = "iteration_end";
pub const HARN_AGENT_EVENT_KIND_ITERATION_START: &str = "iteration_start";
pub const HARN_AGENT_EVENT_KIND_JUDGE_DECISION: &str = "judge_decision";
pub const HARN_AGENT_EVENT_KIND_JUDGE_STARTED: &str = "judge_started";
pub const HARN_AGENT_EVENT_KIND_LLM_CALL_LOG: &str = "llm_call_log";
pub const HARN_AGENT_EVENT_KIND_LLM_FALLBACK_ATTEMPT: &str = "llm_fallback_attempt";
pub const HARN_AGENT_EVENT_KIND_LLM_ROUTING_DECISION: &str = "llm_routing_decision";
pub const HARN_AGENT_EVENT_KIND_LLM_SHADOW_DIFF: &str = "llm_shadow_diff";
pub const HARN_AGENT_EVENT_KIND_LOOP_CHECKPOINT: &str = "loop_checkpoint";
pub const HARN_AGENT_EVENT_KIND_LOOP_CONTROL_DECISION: &str = "loop_control_decision";
pub const HARN_AGENT_EVENT_KIND_LOOP_STUCK: &str = "loop_stuck";
pub const HARN_AGENT_EVENT_KIND_MCP_AUTH_REQUIRED: &str = "mcp_auth_required";
pub const HARN_AGENT_EVENT_KIND_MCP_CATALOG_CHANGED: &str = "mcp_catalog_changed";
pub const HARN_AGENT_EVENT_KIND_MCP_NOTIFICATION: &str = "mcp_notification";
pub const HARN_AGENT_EVENT_KIND_MISSING_TOOL_CALL_VERDICT: &str = "missing_tool_call_verdict";
pub const HARN_AGENT_EVENT_KIND_MODEL_JOB: &str = "model_job";
pub const HARN_AGENT_EVENT_KIND_ORCHESTRATION_DECISION: &str = "orchestration_decision";
pub const HARN_AGENT_EVENT_KIND_PACK_THINKING_STRIPPED: &str = "pack_thinking_stripped";
pub const HARN_AGENT_EVENT_KIND_PROGRESS_REPORTED: &str = "progress_reported";
pub const HARN_AGENT_EVENT_KIND_PROVIDER_USAGE: &str = "provider_usage";
pub const HARN_AGENT_EVENT_KIND_PURPOSE_LABEL: &str = "purpose_label";
pub const HARN_AGENT_EVENT_KIND_REPAIR_OUTPUT_CONTRACT_APPLIED: &str =
    "repair_output_contract_applied";
pub const HARN_AGENT_EVENT_KIND_REQUIRE_SUCCESSFUL_TOOLS_VIOLATION: &str =
    "require_successful_tools_violation";
pub const HARN_AGENT_EVENT_KIND_RESERVED_TERMINAL_VERIFY: &str = "reserved_terminal_verify";
pub const HARN_AGENT_EVENT_KIND_SELF_CONSISTENCY_TIE: &str = "self_consistency_tie";
pub const HARN_AGENT_EVENT_KIND_SEMANTIC_CACHE_HIT: &str = "semantic_cache_hit";
pub const HARN_AGENT_EVENT_KIND_SEMANTIC_CACHE_MISS: &str = "semantic_cache_miss";
pub const HARN_AGENT_EVENT_KIND_SESSION_CLOSED: &str = "session_closed";
pub const HARN_AGENT_EVENT_KIND_SESSION_HEALTH: &str = "session_health";
pub const HARN_AGENT_EVENT_KIND_STEP_JUDGE_DECISION: &str = "step_judge_decision";
pub const HARN_AGENT_EVENT_KIND_SUBAGENT_JOIN: &str = "subagent_join";
pub const HARN_AGENT_EVENT_KIND_SUBAGENT_STOP: &str = "subagent_stop";
pub const HARN_AGENT_EVENT_KIND_TOOL_BATCH_DISPOSITION: &str = "tool_batch_disposition";
pub const HARN_AGENT_EVENT_KIND_TOOL_BATCH_PROPOSAL_RESOLUTION: &str =
    "tool_batch_proposal_resolution";
pub const HARN_AGENT_EVENT_KIND_TOOL_CALL_AUDIT: &str = "tool_call_audit";
pub const HARN_AGENT_EVENT_KIND_TOOL_FORMAT_OVERRIDE: &str = "tool_format_override";
pub const HARN_AGENT_EVENT_KIND_TURN_PHASE_CHANGED: &str = "turn_phase_changed";
pub const HARN_AGENT_EVENT_KIND_TYPED_CHECKPOINT: &str = "typed_checkpoint";

/// Pipeline-loop milestone kinds emitted via `_harn/agentEvent`.
pub const HARN_AGENT_EVENT_KINDS: &[&str] = &[
    "agent_loop_stall_warning",
    "anchor_changed",
    "boundary_failure",
    "budget_circuit_breaker",
    "budget_exhausted",
    "cache_hit",
    "cache_miss",
    "capability_gap",
    "code_librarian_query_nl_fallback",
    "composition_child_call",
    "composition_child_result",
    "composition_error",
    "composition_finish",
    "composition_start",
    "control_outcome",
    "daemon_watchdog_tripped",
    "feedback_injected",
    "final_wrapup",
    "host_attachment",
    "host_tool_result",
    "iteration_end",
    "iteration_start",
    "judge_decision",
    "judge_started",
    "llm_call_log",
    "llm_fallback_attempt",
    "llm_routing_decision",
    "llm_shadow_diff",
    "loop_checkpoint",
    "loop_control_decision",
    "loop_stuck",
    "mcp_auth_required",
    "mcp_catalog_changed",
    "mcp_notification",
    "missing_tool_call_verdict",
    "model_job",
    "orchestration_decision",
    "pack_thinking_stripped",
    "progress_reported",
    "provider_usage",
    "purpose_label",
    "repair_output_contract_applied",
    "require_successful_tools_violation",
    "reserved_terminal_verify",
    "self_consistency_tie",
    "semantic_cache_hit",
    "semantic_cache_miss",
    "session_closed",
    "session_health",
    "step_judge_decision",
    "subagent_join",
    "subagent_stop",
    "tool_batch_disposition",
    "tool_batch_proposal_resolution",
    "tool_call_audit",
    "tool_format_override",
    "turn_phase_changed",
    "typed_checkpoint",
];

pub const AGENT_TERMINAL_CLASS_CONTEXT_OVERFLOW: &str = "context_overflow";
pub const AGENT_TERMINAL_CLASS_PROVIDER_MISCONFIGURED: &str = "provider_misconfigured";
pub const AGENT_TERMINAL_CLASS_PROVIDER_UNAVAILABLE: &str = "provider_unavailable";
pub const AGENT_TERMINAL_CLASS_PROVIDER_CONTENT_POLICY: &str = "provider_content_policy";
pub const AGENT_TERMINAL_CLASS_PROVIDER_BILLING: &str = "provider_billing";
pub const AGENT_TERMINAL_CLASS_RATE_LIMITED: &str = "rate_limited";
pub const AGENT_TERMINAL_CLASS_TIMEOUT: &str = "timeout";
pub const AGENT_TERMINAL_CLASS_RESOURCE_BUSY: &str = "resource_busy";
pub const AGENT_TERMINAL_CLASS_TOOL_POLICY_REJECTED: &str = "tool_policy_rejected";
pub const AGENT_TERMINAL_CLASS_HOST_BRIDGE_UNIMPLEMENTED: &str = "host_bridge_unimplemented";
pub const AGENT_TERMINAL_CLASS_AGENT_LOOP_PROTOCOL_FAILURE: &str = "agent_loop_protocol_failure";
pub const AGENT_TERMINAL_CLASS_PARSE_DROPPED: &str = "parse_dropped";
pub const AGENT_TERMINAL_CLASS_GENERIC_THROW: &str = "generic_throw";
pub const AGENT_TERMINAL_CLASS_MANAGED_SPEND_PAUSED: &str = "managed_spend_paused";
pub const AGENT_TERMINAL_CLASS_MANAGED_ALLOWANCE_UNAVAILABLE: &str =
    "managed_allowance_unavailable";

/// Stable terminal classes carried by typed ACP prompt-error data. Superseded by `HarnAgentTerminalClass`; retained for one release so existing consumers keep compiling.
pub const AGENT_TERMINAL_CLASSES: &[&str] = &[
    "context_overflow",
    "provider_misconfigured",
    "provider_unavailable",
    "provider_content_policy",
    "provider_billing",
    "rate_limited",
    "timeout",
    "resource_busy",
    "tool_policy_rejected",
    "host_bridge_unimplemented",
    "agent_loop_protocol_failure",
    "parse_dropped",
    "generic_throw",
    "managed_spend_paused",
    "managed_allowance_unavailable",
];

pub const AGENT_TERMINAL_KIND_NATURAL: &str = "natural";
pub const AGENT_TERMINAL_KIND_USER_CANCELLED: &str = "user_cancelled";
pub const AGENT_TERMINAL_KIND_POLICY_BUDGET: &str = "policy_budget";
pub const AGENT_TERMINAL_KIND_COMPLETION_UNVERIFIED: &str = "completion_unverified";
pub const AGENT_TERMINAL_KIND_POLICY_NO_PROGRESS: &str = "policy_no_progress";
pub const AGENT_TERMINAL_KIND_POLICY_THRASH: &str = "policy_thrash";
pub const AGENT_TERMINAL_KIND_POLICY_GUARDRAIL: &str = "policy_guardrail";
pub const AGENT_TERMINAL_KIND_POLICY_STOP: &str = "policy_stop";
pub const AGENT_TERMINAL_KIND_PROVIDER_ERROR: &str = "provider_error";
pub const AGENT_TERMINAL_KIND_RUNTIME_ERROR: &str = "runtime_error";
pub const AGENT_TERMINAL_KIND_SUSPENDED: &str = "suspended";
pub const AGENT_TERMINAL_KIND_UNKNOWN: &str = "unknown";

/// Producer-owned agent terminal outcome kinds. Superseded by `HarnAgentTerminalKind`; retained for one release so existing consumers keep compiling.
pub const AGENT_TERMINAL_KINDS: &[&str] = &[
    "natural",
    "user_cancelled",
    "policy_budget",
    "completion_unverified",
    "policy_no_progress",
    "policy_thrash",
    "policy_guardrail",
    "policy_stop",
    "provider_error",
    "runtime_error",
    "suspended",
    "unknown",
];

pub const AGENT_TERMINAL_OWNER_AGENT: &str = "agent";
pub const AGENT_TERMINAL_OWNER_USER: &str = "user";
pub const AGENT_TERMINAL_OWNER_POLICY: &str = "policy";
pub const AGENT_TERMINAL_OWNER_PROVIDER: &str = "provider";
pub const AGENT_TERMINAL_OWNER_HARNESS: &str = "harness";
pub const AGENT_TERMINAL_OWNER_UNKNOWN: &str = "unknown";

/// Owners attributed by producer-owned agent terminal outcomes. Superseded by `HarnAgentTerminalOwner`; retained for one release so existing consumers keep compiling.
pub const AGENT_TERMINAL_OWNERS: &[&str] =
    &["agent", "user", "policy", "provider", "harness", "unknown"];

/// Stable terminal classes carried by typed ACP prompt-error data.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnAgentTerminalClass {
    ContextOverflow,
    ProviderMisconfigured,
    ProviderUnavailable,
    ProviderContentPolicy,
    ProviderBilling,
    RateLimited,
    Timeout,
    ResourceBusy,
    ToolPolicyRejected,
    HostBridgeUnimplemented,
    AgentLoopProtocolFailure,
    ParseDropped,
    GenericThrow,
    ManagedSpendPaused,
    ManagedAllowanceUnavailable,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnAgentTerminalClass {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::ContextOverflow,
        Self::ProviderMisconfigured,
        Self::ProviderUnavailable,
        Self::ProviderContentPolicy,
        Self::ProviderBilling,
        Self::RateLimited,
        Self::Timeout,
        Self::ResourceBusy,
        Self::ToolPolicyRejected,
        Self::HostBridgeUnimplemented,
        Self::AgentLoopProtocolFailure,
        Self::ParseDropped,
        Self::GenericThrow,
        Self::ManagedSpendPaused,
        Self::ManagedAllowanceUnavailable,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::ContextOverflow => "context_overflow",
            Self::ProviderMisconfigured => "provider_misconfigured",
            Self::ProviderUnavailable => "provider_unavailable",
            Self::ProviderContentPolicy => "provider_content_policy",
            Self::ProviderBilling => "provider_billing",
            Self::RateLimited => "rate_limited",
            Self::Timeout => "timeout",
            Self::ResourceBusy => "resource_busy",
            Self::ToolPolicyRejected => "tool_policy_rejected",
            Self::HostBridgeUnimplemented => "host_bridge_unimplemented",
            Self::AgentLoopProtocolFailure => "agent_loop_protocol_failure",
            Self::ParseDropped => "parse_dropped",
            Self::GenericThrow => "generic_throw",
            Self::ManagedSpendPaused => "managed_spend_paused",
            Self::ManagedAllowanceUnavailable => "managed_allowance_unavailable",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "context_overflow" => Self::ContextOverflow,
            "provider_misconfigured" => Self::ProviderMisconfigured,
            "provider_unavailable" => Self::ProviderUnavailable,
            "provider_content_policy" => Self::ProviderContentPolicy,
            "provider_billing" => Self::ProviderBilling,
            "rate_limited" => Self::RateLimited,
            "timeout" => Self::Timeout,
            "resource_busy" => Self::ResourceBusy,
            "tool_policy_rejected" => Self::ToolPolicyRejected,
            "host_bridge_unimplemented" => Self::HostBridgeUnimplemented,
            "agent_loop_protocol_failure" => Self::AgentLoopProtocolFailure,
            "parse_dropped" => Self::ParseDropped,
            "generic_throw" => Self::GenericThrow,
            "managed_spend_paused" => Self::ManagedSpendPaused,
            "managed_allowance_unavailable" => Self::ManagedAllowanceUnavailable,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnAgentTerminalClass {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnAgentTerminalClass> for String {
    fn from(value: HarnAgentTerminalClass) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnAgentTerminalClass {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Producer-owned agent terminal outcome kinds.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnAgentTerminalKind {
    Natural,
    UserCancelled,
    PolicyBudget,
    CompletionUnverified,
    PolicyNoProgress,
    PolicyThrash,
    PolicyGuardrail,
    PolicyStop,
    ProviderError,
    RuntimeError,
    Suspended,
    Unknown,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnAgentTerminalKind {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::Natural,
        Self::UserCancelled,
        Self::PolicyBudget,
        Self::CompletionUnverified,
        Self::PolicyNoProgress,
        Self::PolicyThrash,
        Self::PolicyGuardrail,
        Self::PolicyStop,
        Self::ProviderError,
        Self::RuntimeError,
        Self::Suspended,
        Self::Unknown,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Natural => "natural",
            Self::UserCancelled => "user_cancelled",
            Self::PolicyBudget => "policy_budget",
            Self::CompletionUnverified => "completion_unverified",
            Self::PolicyNoProgress => "policy_no_progress",
            Self::PolicyThrash => "policy_thrash",
            Self::PolicyGuardrail => "policy_guardrail",
            Self::PolicyStop => "policy_stop",
            Self::ProviderError => "provider_error",
            Self::RuntimeError => "runtime_error",
            Self::Suspended => "suspended",
            Self::Unknown => "unknown",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "natural" => Self::Natural,
            "user_cancelled" => Self::UserCancelled,
            "policy_budget" => Self::PolicyBudget,
            "completion_unverified" => Self::CompletionUnverified,
            "policy_no_progress" => Self::PolicyNoProgress,
            "policy_thrash" => Self::PolicyThrash,
            "policy_guardrail" => Self::PolicyGuardrail,
            "policy_stop" => Self::PolicyStop,
            "provider_error" => Self::ProviderError,
            "runtime_error" => Self::RuntimeError,
            "suspended" => Self::Suspended,
            "unknown" => Self::Unknown,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnAgentTerminalKind {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnAgentTerminalKind> for String {
    fn from(value: HarnAgentTerminalKind) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnAgentTerminalKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Owners attributed by producer-owned agent terminal outcomes.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnAgentTerminalOwner {
    Agent,
    User,
    Policy,
    Provider,
    Harness,
    Unknown,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnAgentTerminalOwner {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::Agent,
        Self::User,
        Self::Policy,
        Self::Provider,
        Self::Harness,
        Self::Unknown,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Agent => "agent",
            Self::User => "user",
            Self::Policy => "policy",
            Self::Provider => "provider",
            Self::Harness => "harness",
            Self::Unknown => "unknown",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "agent" => Self::Agent,
            "user" => Self::User,
            "policy" => Self::Policy,
            "provider" => Self::Provider,
            "harness" => Self::Harness,
            "unknown" => Self::Unknown,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnAgentTerminalOwner {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnAgentTerminalOwner> for String {
    fn from(value: HarnAgentTerminalOwner) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnAgentTerminalOwner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Thrown-error categories carried in `category` on the `harn.acp.prompt_error.v1` envelope. Owned by `harn_vm`'s `ErrorCategory`.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnLlmErrorCategory {
    Timeout,
    Auth,
    InvalidRequest,
    RateLimit,
    Overloaded,
    ServerError,
    TransientNetwork,
    ResourceBusy,
    SchemaIncompatible,
    SchemaValidation,
    SchemaStreamAborted,
    ToolError,
    ToolRejected,
    EgressBlocked,
    Cancelled,
    ChannelClosed,
    NotFound,
    CircuitOpen,
    BudgetExceeded,
    Internal,
    Environment,
    Generic,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnLlmErrorCategory {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::Timeout,
        Self::Auth,
        Self::InvalidRequest,
        Self::RateLimit,
        Self::Overloaded,
        Self::ServerError,
        Self::TransientNetwork,
        Self::ResourceBusy,
        Self::SchemaIncompatible,
        Self::SchemaValidation,
        Self::SchemaStreamAborted,
        Self::ToolError,
        Self::ToolRejected,
        Self::EgressBlocked,
        Self::Cancelled,
        Self::ChannelClosed,
        Self::NotFound,
        Self::CircuitOpen,
        Self::BudgetExceeded,
        Self::Internal,
        Self::Environment,
        Self::Generic,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Timeout => "timeout",
            Self::Auth => "auth",
            Self::InvalidRequest => "invalid_request",
            Self::RateLimit => "rate_limit",
            Self::Overloaded => "overloaded",
            Self::ServerError => "server_error",
            Self::TransientNetwork => "transient_network",
            Self::ResourceBusy => "resource_busy",
            Self::SchemaIncompatible => "schema_incompatible",
            Self::SchemaValidation => "schema_validation",
            Self::SchemaStreamAborted => "schema_stream_aborted",
            Self::ToolError => "tool_error",
            Self::ToolRejected => "tool_rejected",
            Self::EgressBlocked => "egress_blocked",
            Self::Cancelled => "cancelled",
            Self::ChannelClosed => "channel_closed",
            Self::NotFound => "not_found",
            Self::CircuitOpen => "circuit_open",
            Self::BudgetExceeded => "budget_exceeded",
            Self::Internal => "internal",
            Self::Environment => "environment",
            Self::Generic => "generic",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "timeout" => Self::Timeout,
            "auth" => Self::Auth,
            "invalid_request" => Self::InvalidRequest,
            "rate_limit" => Self::RateLimit,
            "overloaded" => Self::Overloaded,
            "server_error" => Self::ServerError,
            "transient_network" => Self::TransientNetwork,
            "resource_busy" => Self::ResourceBusy,
            "schema_incompatible" => Self::SchemaIncompatible,
            "schema_validation" => Self::SchemaValidation,
            "schema_stream_aborted" => Self::SchemaStreamAborted,
            "tool_error" => Self::ToolError,
            "tool_rejected" => Self::ToolRejected,
            "egress_blocked" => Self::EgressBlocked,
            "cancelled" => Self::Cancelled,
            "channel_closed" => Self::ChannelClosed,
            "not_found" => Self::NotFound,
            "circuit_open" => Self::CircuitOpen,
            "budget_exceeded" => Self::BudgetExceeded,
            "internal" => Self::Internal,
            "environment" => Self::Environment,
            "generic" => Self::Generic,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnLlmErrorCategory {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnLlmErrorCategory> for String {
    fn from(value: HarnLlmErrorCategory) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnLlmErrorCategory {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Coarse retry semantics carried in `kind` on the `harn.acp.prompt_error.v1` envelope. Owned by `harn_vm`'s `LlmErrorKind`. `transient` means a byte-identical replay may succeed; `terminal` means it cannot.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnLlmErrorKind {
    Transient,
    Terminal,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnLlmErrorKind {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[Self::Transient, Self::Terminal];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Transient => "transient",
            Self::Terminal => "terminal",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "transient" => Self::Transient,
            "terminal" => Self::Terminal,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnLlmErrorKind {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnLlmErrorKind> for String {
    fn from(value: HarnLlmErrorKind) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnLlmErrorKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Canonical LLM failure reason carried in `reason` on the `harn.acp.prompt_error.v1` envelope. Owned by `harn_vm`'s `LlmErrorReason`. Includes local policy refusals before provider I/O. The sibling `code` field is opaque diagnostic text with no closed set; branch on `reason` instead.
/// Open vocabulary: unit variants are the values this binding was generated from, and `Unrecognized` carries any other string verbatim so a newer Harn never breaks an older consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum HarnLlmErrorReason {
    RateLimit,
    ServerError,
    NetworkError,
    Timeout,
    AuthFailure,
    ContextOverflow,
    ContentPolicy,
    InvalidRequest,
    InvalidResponse,
    ModelUnavailable,
    EmptyGeneration,
    BillingLimit,
    OutputBudgetExhausted,
    Unknown,
    PolicyDenied,
    ManagedSpendPaused,
    ManagedAllowanceUnavailable,
    /// A wire value outside the vocabulary this binding was generated from. Preserved verbatim.
    Unrecognized(String),
}

impl HarnLlmErrorReason {
    /// Every value this binding was generated from, in wire order.
    /// Excludes the `Unrecognized` escape.
    pub const KNOWN: &'static [Self] = &[
        Self::RateLimit,
        Self::ServerError,
        Self::NetworkError,
        Self::Timeout,
        Self::AuthFailure,
        Self::ContextOverflow,
        Self::ContentPolicy,
        Self::InvalidRequest,
        Self::InvalidResponse,
        Self::ModelUnavailable,
        Self::EmptyGeneration,
        Self::BillingLimit,
        Self::OutputBudgetExhausted,
        Self::Unknown,
        Self::PolicyDenied,
        Self::ManagedSpendPaused,
        Self::ManagedAllowanceUnavailable,
    ];

    /// The JSON wire string for this value.
    pub fn as_str(&self) -> &str {
        match self {
            Self::RateLimit => "rate_limit",
            Self::ServerError => "server_error",
            Self::NetworkError => "network_error",
            Self::Timeout => "timeout",
            Self::AuthFailure => "auth_failure",
            Self::ContextOverflow => "context_overflow",
            Self::ContentPolicy => "content_policy",
            Self::InvalidRequest => "invalid_request",
            Self::InvalidResponse => "invalid_response",
            Self::ModelUnavailable => "model_unavailable",
            Self::EmptyGeneration => "empty_generation",
            Self::BillingLimit => "billing_limit",
            Self::OutputBudgetExhausted => "output_budget_exhausted",
            Self::Unknown => "unknown",
            Self::PolicyDenied => "policy_denied",
            Self::ManagedSpendPaused => "managed_spend_paused",
            Self::ManagedAllowanceUnavailable => "managed_allowance_unavailable",
            Self::Unrecognized(value) => value.as_str(),
        }
    }

    /// Parse a wire string. An unrecognized value is preserved rather than rejected.
    pub fn from_wire(value: &str) -> Self {
        match value {
            "rate_limit" => Self::RateLimit,
            "server_error" => Self::ServerError,
            "network_error" => Self::NetworkError,
            "timeout" => Self::Timeout,
            "auth_failure" => Self::AuthFailure,
            "context_overflow" => Self::ContextOverflow,
            "content_policy" => Self::ContentPolicy,
            "invalid_request" => Self::InvalidRequest,
            "invalid_response" => Self::InvalidResponse,
            "model_unavailable" => Self::ModelUnavailable,
            "empty_generation" => Self::EmptyGeneration,
            "billing_limit" => Self::BillingLimit,
            "output_budget_exhausted" => Self::OutputBudgetExhausted,
            "unknown" => Self::Unknown,
            "policy_denied" => Self::PolicyDenied,
            "managed_spend_paused" => Self::ManagedSpendPaused,
            "managed_allowance_unavailable" => Self::ManagedAllowanceUnavailable,
            other => Self::Unrecognized(other.to_string()),
        }
    }

    /// Whether this value is part of the vocabulary this binding was generated from.
    pub fn is_known(&self) -> bool {
        !matches!(self, Self::Unrecognized(_))
    }
}

impl From<String> for HarnLlmErrorReason {
    fn from(value: String) -> Self {
        Self::from_wire(&value)
    }
}

impl From<HarnLlmErrorReason> for String {
    fn from(value: HarnLlmErrorReason) -> Self {
        value.as_str().to_string()
    }
}

impl std::fmt::Display for HarnLlmErrorReason {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

pub const HARN_PROMPT_RESULT_EXTENSION_FIELD_TERMINAL: &str = "terminal";
pub const HARN_PROMPT_RESULT_EXTENSION_FIELD_GOAL_OUTCOME: &str = "goal_outcome";

/// `_meta.harn` extension keys on successful ACP prompt results.
pub const HARN_PROMPT_RESULT_EXTENSION_FIELDS: &[&str] = &["terminal", "goal_outcome"];

pub const HARN_CONTENT_EXTENSION_FIELD_PERMISSION_PREVIEW: &str = "permission_preview";
pub const HARN_CONTENT_EXTENSION_FIELD_VISIBLE_DELTA: &str = "visible_delta";
pub const HARN_CONTENT_EXTENSION_FIELD_VISIBLE_TEXT: &str = "visible_text";

/// `_meta.harn` extension keys Harn attaches to ACP content.
pub const HARN_CONTENT_EXTENSION_FIELDS: &[&str] =
    &["permission_preview", "visible_delta", "visible_text"];

pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_AUDIT: &str = "audit";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_CHANGEDPATHS: &str = "changedPaths";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_DATA: &str = "data";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_DURATIONMS: &str = "durationMs";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_ERROR: &str = "error";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_ERRORCATEGORY: &str = "errorCategory";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_EXECUTIONDURATIONMS: &str = "executionDurationMs";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_EXECUTOR: &str = "executor";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_HEALTH: &str = "health";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_INTENT: &str = "intent";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_MUTATIONSTATUS: &str = "mutationStatus";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_PARSING: &str = "parsing";
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_RAWINPUTPARTIAL: &str = "rawInputPartial";

/// `_meta.harn` tool-lifecycle extension keys on tool_call / tool_call_update notifications.
pub const HARN_TOOL_LIFECYCLE_EXTENSION_FIELDS: &[&str] = &[
    "audit",
    "changedPaths",
    "data",
    "durationMs",
    "error",
    "errorCategory",
    "executionDurationMs",
    "executor",
    "health",
    "intent",
    "mutationStatus",
    "parsing",
    "rawInputPartial",
];

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPArtifactUpdateMetaHarn {
    #[serde(rename = "artifactId")]
    pub artifact_id: String,
    pub title: Option<String>,
    pub spec: Value,
    pub metadata: Value,
    pub provenance: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "mimeType")]
    pub mime_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "sizeBytes")]
    pub size_bytes: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPArtifactUpdateMeta {
    pub harn: ACPArtifactUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPArtifactUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPArtifactUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPAvailableCommandsUpdateMetaHarn {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPAvailableCommandsUpdateMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harn: Option<ACPAvailableCommandsUpdateMetaHarn>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPAvailableCommandsUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "availableCommands")]
    pub available_commands: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "_meta")]
    pub meta: Option<ACPAvailableCommandsUpdateMeta>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPFsWatchUpdateMetaHarn {
    #[serde(rename = "subscriptionId")]
    pub subscription_id: String,
    pub events: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPFsWatchUpdateMeta {
    pub harn: ACPFsWatchUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPFsWatchUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPFsWatchUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHandoffUpdateMetaHarn {
    #[serde(rename = "handoffId")]
    pub handoff_id: String,
    #[serde(rename = "artifactId")]
    pub artifact_id: String,
    pub handoff: std::collections::BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHandoffUpdateMeta {
    pub harn: ACPHandoffUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHandoffUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPHandoffUpdateMeta,
}
