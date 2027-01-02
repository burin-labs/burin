use burin_tui_engine::RenderEvent;
use burin_tui_host::{HostSessionControls, ProviderCredentialStore};
use burin_tui_permissions::permission_policy::{
    default_interactive_rung, ApprovalRung, PolicyFilePaths,
};

use burin_tui_render::{
    AccessibilityMode, Composer, MentionSpan, TranscriptCache, FOLLOW_TRANSCRIPT_TAIL,
};
use burin_tui_session_core::TurnAccumulator;
mod background_updates;
mod cancelled_prompt_receipts;
mod review_response;
mod session_goal_clear;
mod session_inputs;
mod session_reset;
use burin_tui_state::{
    ActiveSkillStore, Overlay, RuntimeStore, SessionTimelineStore, TimelineStore, UiStateStore,
};
use burin_tui_util::agent_config::SpendCeilingSource;
use burin_tui_util::notification_config::NotificationConfig;
use burin_tui_util::session_config::MidTurnDelivery;
use burin_tui_util::skill_state::SkillStateSnapshot;
use burin_tui_util::{mcp_config, model_catalog, setup_guide, workspace_anchor};
use burin_tui_widgets::ListPicker;
use serde_json::Value;
pub(crate) use session_goal_clear::SessionGoalClearState;
pub use session_inputs::SessionInputSync;
pub(crate) use session_reset::SessionReset;
use std::collections::HashMap;
use std::sync::{atomic::AtomicBool, Arc};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};

use super::restore::session_id_from_restore_result;
use super::{
    background_update::{BackgroundUpdate, PendingCheckpointSubmission, PromptSave},
    deferred_command::DeferredConversationCommand,
};
use burin_tui_headless::control_socket::RemoteControl;

use crate::view::{selected_model_label, slash_input_known, NoticeModel, ViewModel};

use super::followups::FollowUpSuggestion;
use super::lane::LaneState;
use super::plan_workspace::PlanWorkspace;
pub use host_config::AppHostConfig;
pub use mcp::{McpPickerEntry, PendingMcpAuth};

pub use super::approval::{ApprovalReplyKind, CardApproval, PendingApproval};
use super::model_picker::ModelPickerState;
use super::overlay_data::{
    append_feedback, apply_subagent_worker_update as apply_worker_update_to_subagent_pane,
    channel_pane, feedback_pane, feedback_receipt, load_changelog_preview, prompt_catalog_pane,
    skill_catalog_pane, subagent_handoff_from_value, subagent_pane, FeedbackContext, OverlayData,
    PromptHistorySearchPane, SettingsRuntimeView, SubagentWorkerUpdate, TranscriptSearchPane,
};
pub(in crate::core) use queued_prompts::PromptQueueOrigin;
pub use queued_prompts::QueuedPrompt;

const DEFAULT_TOOL_RESULT_SPOOL_THRESHOLD_BYTES: usize = 32 * 1024;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum ConversationPersistenceState {
    #[default]
    Unchecked,
    Healthy,
    Failed {
        stage: ConversationPersistenceFailureStage,
        reason: String,
    },
}

impl ConversationPersistenceState {
    pub fn is_failed_at(&self, stage: ConversationPersistenceFailureStage) -> bool {
        matches!(self, Self::Failed { stage: failed, .. } if *failed == stage)
    }

    pub fn record_success(&mut self, stage: ConversationPersistenceFailureStage) {
        if matches!(self, Self::Failed { stage: failed, .. } if *failed != stage) {
            return;
        }
        *self = Self::Healthy;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConversationPersistenceFailureStage {
    StartupProbe,
    SessionSeed,
    TurnWrite,
    FeedbackWrite,
}

/// Feature flag gating purpose-label headings over grouped tool calls. Absent
/// from the flag cache resolves to off, which is the intended default.
pub const PURPOSE_LABELS_FLAG: &str = "tui.purpose_labels";

pub struct App {
    pub session_inputs: Arc<burin_tui_host::session_inputs::SessionInputManager>,
    pub session_input_sync: SessionInputSync,
    pub project_root: String,
    pub offline_demo: Option<crate::first_run::OfflineDemo>,
    /// A first-use pipeline warm still compiling. The first turn stops it
    /// ([`crate::first_use_warm::FirstUseWarm::stop`]); dropping the app stops
    /// it too.
    pub first_use_warm: Option<crate::first_use_warm::FirstUseWarm>,
    /// Resolved once at startup: whether `purpose_label` events Harn publishes
    /// are drawn as transcript headings. Harn still owns whether it emits any.
    pub purpose_labels_enabled: bool,
    pub timeline: TimelineStore,
    pub harn_timeline: SessionTimelineStore,
    pub runtime: RuntimeStore,
    /// Deterministic session-level continuation policy. Harn owns each turn;
    /// this state only decides whether an idle lane may start another one.
    pub lane: LaneState,
    pub monitor_delivery: super::monitor::MonitorDelivery,
    pub signal_settings: burin_tui_util::signals_config::SignalsConfig,
    /// Per-turn reduction of the decoded ACP stream, shared verbatim with the
    /// headless driver (burin#3754). Every event flowing through
    /// `apply_render_event` is folded into this accumulator, so the interactive
    /// surface reads the SAME reduced quantities (usage running-totals, the
    /// tool-call ledger, TTFT, iteration/attempt counts, the escalation receipt,
    /// budget-exhausted detection, stance/skill state, grouped assistant text)
    /// that the JSON envelope does — instead of re-deriving them from the raw
    /// frames. Reset at each fresh turn start (`submit_prompt_blocks`), mirroring
    /// where headless default-constructs its `DrainedPromptTurn`. The
    /// session-cumulative HUD sink stays on [`RuntimeStore`]; this reducer is the
    /// single source of the per-event *policy* the HUD/timeline are fed from.
    pub turn_acc: TurnAccumulator,
    /// The in-flight turn's `runtime.set_result` payload — the final assistant
    /// reply text harn set via `host_set_result`, captured from the responder's
    /// post-dispatch slot via `HostResponder::take_result` as the host-request
    /// pump answers each `host/call` (see `runtime::handle_frame_render_request`).
    /// It is the ONLY source of the turn's visible reply when the model streamed no
    /// `AgentMessageChunk`/`call_progress` deltas (streaming off, or a provider
    /// that returns the whole reply in one non-chunked response); the interactive
    /// `Response` handler falls back to it so a Response-only reply is never
    /// silently dropped (burin#3762). Mirrors the headless driver's
    /// `responder.take_result()`. Reset at each fresh turn start.
    pub turn_final_reply: Option<Value>,
    /// Provider and model the running or last turn started with. A model picked
    /// since then does not write that turn's name or notification summary.
    pub(crate) turn_route: Option<(String, String)>,
    pub composer: Composer,
    /// Project-local prompt input history (#4051): submitted prompts, oldest
    /// first / newest last. Seeded at startup, appended on submit, and read by
    /// the composer Up/Down recall + Ctrl+R reverse-search overlay.
    pub input_history: burin_tui_util::input_history::InputHistory,
    /// Recall cursor into [`App::input_history`] while stepping with Up/Down.
    /// `None` means the composer holds a live (un-recalled) draft. `Some(i)`
    /// indexes `input_history.entries()` (chronological).
    pub history_recall_cursor: Option<usize>,
    /// The live draft saved when recall first steps off it, restored when the
    /// user steps Down past the newest entry.
    pub history_recall_draft: Option<Composer>,
    /// Inline autocomplete menu owned by the composer (`/` commands or `@`
    /// file mentions). Unlike full-screen overlays, typing still targets the
    /// composer while this is mounted; only arrows/Tab/Enter are intercepted.
    pub composer_menu: Option<ComposerMenu>,
    /// Transient-UI state: the active overlay, soft focus, the notice line.
    pub ui: UiStateStore,
    /// Transcript top offset, or `FOLLOW_TRANSCRIPT_TAIL` while new rows should
    /// remain visible. Rendering measures the wrapped bottom for paging.
    pub scroll: u16,
    /// Monotonic animation frame for running-state chrome. The render config
    /// decides whether this becomes a braille spinner or static text.
    pub spinner_frame: usize,
    /// Recent-turn window size (resolved from `BURIN_TUI_VISIBLE_TURNS`).
    pub visible_turns: usize,
    /// Full tool results at or above this size are written to `.burin` and the
    /// transcript keeps a compact pointer.
    pub tool_result_spool_threshold_bytes: usize,
    /// The active session id, set after `session/new`.
    pub session_id: Option<String>,
    /// Last failed `session/load` as the engine said it, for `/session inspect`.
    /// The primary notice uses [`burin_tui_util::session_load_error`] instead.
    pub last_session_load_error: Option<String>,
    /// Prior ACP session this conversation continues (`parentSessionId` on
    /// disk). Set when `session/new` replaces a failed load/restart, or when
    /// forking; re-hydrated from the canonical session timeline on `session/load`
    /// so incremental persists keep the lineage link (bc#5342 / #4072).
    pub parent_session_id: Option<String>,
    /// Typed conversation-persistence health. The failure stage and reason stay
    /// inspectable after the LOUD status notice is raised; a successful write
    /// restores `Healthy`.
    pub persistence_state: ConversationPersistenceState,
    /// Whether this session has already been offered to the namer.
    ///
    /// Naming runs ONCE per session: at t=0 the session gets a deterministic
    /// name, and the first settled turn replaces it. Re-running it every turn is
    /// what used to make an unpinned name move under the user (bc#6905).
    pub session_naming_attempted: bool,
    /// A turn just settled and owes one unconditional terminal repaint. Set by
    /// `finish_turn` (which folds the full settled text + adopted session totals
    /// into state synchronously) and consumed by the render loop, which then
    /// paints the settled state on WHATEVER arm observed the turn end — a
    /// terminal frame, a closed frames channel, or engine exit. This makes
    /// "turn settled -> screen repainted" an explicit invariant instead of an
    /// emergent property of render-request coalescing, so a settle can never
    /// leave the screen showing the last coalesced streaming frame (truncated
    /// tail + frozen token HUD) while state and disk hold the full text.
    pub settle_repaint_armed: bool,
    /// Machine-global notification preferences (opt-in turn-end / needs-input
    /// toasts). Loaded once at startup and refreshed on `/notify` mutations;
    /// default OFF so nothing changes for existing users until they opt in.
    pub notification_config: NotificationConfig,
    /// Explicit local engine authority; remote sessions have no local helper store.
    pub model_children: Option<burin_tui_engine::ModelChildCapability>,
    /// Whether a fresh interactive session requests workspace checkpoints.
    pub workspace_checkpoint_on_new: bool,
    /// Whether the terminal currently holds focus (DEC mode 1004 reporting).
    /// Drives the notification focus gate; defaults to `true` (assume focused).
    pub terminal_focused: bool,
    /// Whether a persistent tab-title "ready" indicator is currently set (a
    /// turn-end / needs-input notification fired while unfocused). Guards the
    /// title-stack push/pop so it stays balanced across repeated fires, and is
    /// reset when the user returns (focus-gain or the next prompt submit).
    pub ready_indicator_active: bool,
    /// Stop and steer arriving on this session's local control socket, for an
    /// operator driving it from a second process on this machine.
    ///
    /// Handed over on `App` because the socket owns only its accept loop, and
    /// applying a control needs the ACP transport, which only the app loop may
    /// touch.
    pub session_control_rx: Option<UnboundedReceiver<RemoteControl>>,
    /// The bound control endpoint and the record that advertises it.
    ///
    /// Owned here rather than parked in `main` because it is not inert: the
    /// accepted counter moves when a control is applied, and the advertised
    /// session id has to follow `session_id` when a session is loaded. Both
    /// are app-loop facts, so the app owns the binding.
    pub session_control: Option<session_control::SessionControlBinding>,
    shown_chat: Option<open_chat::ShownChat>,
    /// Whether the connected Harn runtime advertised ACP `session/load`.
    pub session_load_supported: bool,
    /// Whether the active Harn route advertises image prompt support (ACP
    /// `agentCapabilities.promptCapabilities.image`). Gates image attachment
    /// (#3219). Defaults to `true` so attachment is allowed until the runtime
    /// tells us otherwise (unknown = capable; Harn degrades if it must).
    pub image_input_supported: bool,
    /// In-flight `session/load`, if the sessions picker is switching sessions.
    pub pending_session_load: Option<PendingSessionLoad>,
    /// A clear is opening and configuring a fresh session; prompts must wait.
    pub(crate) pending_session_reset: Option<SessionReset>,
    /// Loaded session waiting for Harn's typed recap projection. Buffered raw
    /// replay is retained only as a compatibility fallback.
    pub pending_session_recap_restore: Option<PendingSessionRecapRestore>,
    /// Sessions cannot accept new work while their old goal is being cleared.
    pub(crate) session_goal_clears: HashMap<String, SessionGoalClearState>,
    /// In-flight command requests that need to render their ACP response.
    pub pending_command_responses: HashMap<u64, PendingCommandResponse>,
    /// One ordered model/thought-level config transaction. Harn exposes these
    /// as separate ACP requests, so the TUI waits for the model ACK before
    /// sending the effort pin and adopts local state only after the final ACK.
    pending_model_config_change: Option<PendingModelConfigChange>,
    /// Fork response that should switch the UI into the newly-created session.
    pub queued_fork_to_new_session_load: Option<QueuedForkToNewSessionLoad>,
    pub queued_canonical_fork: Option<canonical_fork::QueuedCanonicalFork>,
    pub rewind: rewind::RewindState,
    /// Workspace-anchor mutation queued after a session handoff completes.
    pub queued_workspace_anchor_request: Option<workspace_anchor::WorkspaceAnchorCommand>,
    /// JSON-RPC id of the in-flight `session/prompt`, if a turn is running.
    pub active_prompt_id: Option<u64>,
    pub(crate) cancelled_prompt_receipts: cancelled_prompt_receipts::CancelledPromptReceipts,
    /// Drop turn-scoped frames after a local interrupt until Harn's terminal
    /// response arrives (or a new prompt/session starts).
    pub(crate) ignore_late_turn_frames: bool,
    /// Calls a local interrupt closed as stopped. Their one late frame, Harn's
    /// terminal update, passes the quarantine so the row can say what the call
    /// did instead of what the interrupt guessed.
    pub(crate) stopped_tool_calls: std::collections::HashSet<String>,
    /// The latest conversation-mutating slash command that was intentionally
    /// deferred until the current prompt produces a terminal render event.
    pub(super) deferred_conversation_command: Option<DeferredConversationCommand>,
    /// Messages submitted while a turn is running, sent as delivery prompts and
    /// kept visible until the turn ends so Enter never appears to swallow one.
    pub pending_steering: Vec<PendingSteeringMessage>,
    /// Every delivery prompt Harn has not answered, from any source here.
    pub(crate) prompt_deliveries: burin_tui_session_core::PromptDeliveries,
    /// A turn Harn opened for a delivery prompt is running. No request of ours
    /// spans it; `state_update` reports its start and end, or, when its
    /// message never got in, the opener's own answer does. Holds that opener's
    /// request id when this client sent it.
    pub(crate) harn_opened_turn: Option<Option<u64>>,
    /// The mode the latest turn started in. `runtime.mode()` is the one shown,
    /// which the person may change while that turn runs.
    pub(crate) turn_mode: burin_tui_state::AgentMode,
    /// Socket steers whose controller waits for Harn's insertion receipt.
    pub(crate) pending_session_control_steers:
        HashMap<u64, burin_tui_headless::control_socket::RemoteControl>,
    /// Withdrawals a `/replace` sent, keyed by the withdrawn request.
    pub(crate) prompt_replacements: HashMap<u64, prompt_deliveries::PromptReplacement>,
    /// Replacements Harn confirmed withdrawn, waiting for a transport to resend.
    pub(crate) queued_prompt_resends: Vec<prompt_deliveries::PromptReplacement>,
    /// Messages on their way back to the message box after a stop.
    pub(crate) stopped_messages: Vec<prompt_deliveries::StoppedMessage>,
    /// The command line being run, or empty while Burin sends a message of its
    /// own accord. Either way, what goes out is not what was typed.
    pub(crate) command_line: Option<String>,
    /// The `command_line` behind each chat message that has one, by message id,
    /// for as long as messages are waiting.
    pub(crate) typed_for: HashMap<String, String>,
    /// What a mid-turn submit does: redirect the running turn, interrupt it, or
    /// wait for it. Read once from `~/.burin/config.json` (`tui.session
    /// .midTurnDelivery`); absent means steer, which is what every build before
    /// the setting did.
    pub mid_turn_delivery: MidTurnDelivery,
    /// Prompts held until there is a ready session to deliver them to, then
    /// submitted as new turns in order.
    pub queued_prompts: Vec<QueuedPrompt>,
    /// UI theme (`auto` | `dark` | `light`), set by `/theme`.
    pub theme: String,
    /// Persisted accessibility preference (`on` | `off` | `auto`).
    pub accessibility_mode: AccessibilityMode,
    /// Which of the three spend-ceiling layers produced the cap the HUD shows
    /// (bc#8750). The number alone is not actionable: a person who sees
    /// `$0.11 / $1.00` and set nothing cannot tell whether the ceiling is
    /// theirs, their operator's, or the product's, nor which one to edit. The
    /// resolver already decides this; it was simply dropped on the way to the
    /// UI, because `SpendLimits` carries only the two numbers it renders.
    pub spend_ceiling_source: SpendCeilingSource,
    /// Stable shared settings path resolved at startup.
    /// Keeping it on the app prevents later process-env changes from retargeting
    /// accessibility, notification, or session writes during the same session.
    pub settings_config_path: Option<std::path::PathBuf>,
    /// Permission-policy files this session evaluates. Resolved at construction
    /// so a later process-env change cannot retarget interactive approval.
    pub policy_files: PolicyFilePaths,
    /// Effective screen-reader layout toggle after env/config resolution.
    pub accessible: bool,
    /// Mouse capture as the user wants it (`/mouse on|off`, persisted as
    /// `tui.mouse`). The UI loop applies a change of this flag to the terminal
    /// on the next frame, so the terminal is never in a mode the app did not
    /// ask for.
    pub mouse_capture: bool,
    /// Whether this terminal can capture the mouse at all (a TTY, not
    /// `TERM=dumb`, no `BURIN_TUI_NO_MOUSE`/`BURIN_TUI_MOUSE` force). False
    /// means `/mouse on` saves the preference without changing this session.
    pub mouse_available: bool,
    /// The in-flight tool-approval request (HITL modal), with its cursor state.
    /// Populated when a `session/request_permission` host request arrives on the
    /// interactive path; cleared once the user chooses (and the reply is sent).
    pub approval: Option<PendingApproval>,
    /// Cards that arrived while another was open, oldest first.
    pub(crate) waiting_approvals: std::collections::VecDeque<super::approval::WaitingApproval>,
    pub(crate) keys_ignored_since: Option<tokio::time::Instant>,
    /// The message being written when a question took the message field.
    pub(crate) draft_behind_question: Option<Composer>,
    /// Session-scoped approval rung used by the interactive permission path.
    ///
    /// A rung, not a bare `ApprovalMode`, because the mode alone cannot
    /// express the two rungs a person could not previously reach: `auto-review`
    /// and `never` share their rule set with `auto-edit` and `auto` and differ
    /// only in who answers an `ask` (bc#8752). Read the rule set through
    /// [`App::approval_mode`].
    ///
    /// Starts at the configured standing choice, falling back to
    /// `default_interactive_rung()`. `/approve` and the Settings pane mutate it
    /// through [`App::set_approval_rung`].
    pub approval_rung: ApprovalRung,
    /// How many tool-approval requests a person has answered this session.
    ///
    /// Counts answers, not requests: the standing-choice hint is earned by
    /// having repeatedly done the work by hand, which is the moment bc#8752
    /// says a person should be told a standing choice exists.
    pub approvals_answered: u32,
    /// Whether the standing-choice hint has already been shown this session.
    /// Shown once. A hint that returns every few approvals is the noise the
    /// same session complained about.
    pub standing_approval_hint_shown: bool,
    /// Whether this session has already put the workspace-trust question to the
    /// user.
    ///
    /// Session startup runs again after a Harn restart, and re-asking a
    /// question the user already answered reads as the app not having listened.
    /// Set whether the answer was yes or no.
    pub workspace_trust_prompted: bool,
    /// Ask once this session whether `gh` may use the person's login.
    pub github_login_can_be_offered: bool,
    /// Startup fact for the first-run contract (`burin_host_core::first_run`):
    /// whether a hosted provider credential exists. The trust and
    /// saved-destination facts are read fresh when the card is due.
    pub first_run_hosted_credential: bool,
    /// Whether this start asks where requests run at all.
    pub first_run_asks_destination: bool,
    /// Nothing could answer at startup, and the folder's `.env` waits for trust.
    pub awaits_folder_keys: bool,
    pub model_suggestion: Option<burin_host_core::ModelRoute>,
    pub model_suggestion_providers: Vec<String>,
    pub model_after_privacy_restart: Option<burin_host_core::ModelRoute>,
    pub(crate) project_permissions: project_permissions::ProjectPermissions,
    pub(crate) folder_consent: folder_consent::FolderConsent,
    /// Whether a non-natural terminal checkpoint already explained why this turn
    /// stopped.
    ///
    /// Harn settles such a turn with a `Response` frame right after the
    /// checkpoint, and the turn-end convergence verdict it raises is a transient
    /// notice, which evicts the sticky explanation from the status bar. The stop
    /// is the more important of the two facts, so the verdict goes to the
    /// transcript only while this is set. Cleared when the turn settles.
    pub turn_ended_on_terminal_stop: bool,
    /// Last filesystem apply mode requested for this session. Harn defaults to
    /// live writes; `/apply-mode` updates this mirror after the ACP request is
    /// accepted by the transport.
    pub fs_apply_mode: FsApplyMode,
    /// Transient focus/editor state around Harn's canonical plan document.
    /// Replayed plan events reconstruct this; the TUI owns no plan store.
    pub plan_workspace: Option<PlanWorkspace>,
    /// An approved, revision-pinned execution prompt waiting for the runtime
    /// loop to perform the plan-mode -> agent-mode handoff.
    pub queued_plan_execution: Option<String>,
    /// Harn skills active for the current or most recent turn.
    pub active_skills: ActiveSkillStore,
    /// Harn skill activation/load states observed for the current or most recent turn.
    pub skill_states: Vec<SkillStateSnapshot>,
    /// The model/sessions/MCP picker when one is mounted. `None` for other
    /// overlays.
    pub picker: Option<ListPicker>,
    /// Catalog-driven model picker. Kept separate from the generic picker so
    /// family grids do not leak model policy into the reusable list widget.
    pub model_picker: Option<ModelPickerState>,
    /// When a sub-picker/editor is launched *from* another overlay (e.g. the
    /// model picker opened from the Settings overlay), the overlay to return to
    /// on confirm or cancel — instead of closing all the way to the transcript.
    /// One level is enough for today's flows; `None` means "close on dismiss".
    pub overlay_return: Option<Overlay>,
    /// Catalog-derived first-run model/provider setup guidance.
    pub setup_guide: setup_guide::SetupGuide,
    /// File-backed/non-picker overlay snapshots prepared when a pane opens.
    pub overlay_data: OverlayData,
    /// Grounded post-turn follow-ups derived from the just-finished turn's
    /// local artifacts. Accepting one only prefills the composer.
    pub follow_up_suggestions: Vec<FollowUpSuggestion>,
    /// Rows backing the MCP picker. The row IDs are indices into this vector.
    pub mcp_picker_entries: Vec<McpPickerEntry>,
    /// In-flight `mcp/catalog` request id, so the response updates the picker.
    pub pending_mcp_catalog_request_id: Option<u64>,
    /// In-flight `mcp/authorize` request id, so the response can show/open URL.
    pub pending_mcp_authorize_request_id: Option<u64>,
    /// In-flight `mcp/oauth_callback` request id.
    pub pending_mcp_callback_request_id: Option<u64>,
    /// One-shot hidden composer entry armed by `/keys set <provider>`.
    pub pending_credential_entry: Option<PendingCredentialEntry>,
    /// In-flight Harn session timeline snapshot request id.
    pub pending_session_timeline_query_request_id: Option<u64>,
    /// In-flight Harn session timeline subscription request id.
    pub pending_session_timeline_subscribe_request_id: Option<u64>,
    /// Request a fresh Harn timeline snapshot once the runtime loop can send.
    pub queued_session_timeline_query: bool,
    /// Subscribe to Harn timeline appends after the latest snapshot lands.
    pub queued_session_timeline_subscribe: bool,
    /// Auth cue from Harn's `mcp_auth_required` event waiting for the runtime
    /// loop to send `mcp/authorize` over the transport.
    pub queued_mcp_auth: Option<PendingMcpAuth>,
    /// Harn reported `mcp_catalog_changed`; the runtime loop refreshes the
    /// picker through `mcp/catalog` when it can send on the transport.
    pub queued_mcp_catalog_refresh: bool,
    /// Set once the user asks to quit; the loop exits after the next tick.
    pub should_quit: bool,
    /// Store work the accepted quit left for the bounded exit path.
    pub quit_store_cleanup: Option<super::lifecycle::QuitStoreCleanup>,
    /// Set by `/restart-harn`; the interactive owner loop tears down the
    /// in-process ACP transport and reloads the current session.
    pub restart_harn_requested: bool,
    /// The folder was trusted during a turn: reconnect once that turn ends.
    pub restart_after_turn: bool,
    /// Follows the folder's trust and the privacy limit, which another window
    /// can take away.
    pub trust_watch: Option<burin_tui_util::workspace_trust::TrustWatch>,
    /// A reply was stopped because of that, and the person still has to be
    /// told once the engine is back.
    pub reply_stopped_for: Option<burin_tui_util::workspace_trust::TakenAway>,
    /// What the next such notice adds about messages that could not be kept.
    pub(crate) discarded_notice: String,
    /// The privacy limit the running engine started with. It keeps that one.
    pub engine_privacy: Option<burin_tui_util::privacy_profile::PrivacyProfile>,
    /// Explicit edit held until the old runtime is confirmed stopped.
    pub pending_privacy_edit: Option<burin_tui_util::privacy_profile::PrivacyProfileEdit>,
    /// Composer text a person pressed Enter on before the session could take it:
    /// during that edit, or with a first-run card open. Sent once ready.
    pub prompt_held_until_ready: Option<String>,
    /// Whether this runtime owns the Harn supervisor it is connected to. The
    /// default in-process transport does; an external ACP WebSocket endpoint
    /// must be restarted by its own supervisor.
    pub restart_harn_supported: bool,
    /// Per-message memo of rendered assistant markdown. Owned by the app and lent
    /// immutably to each draw; it makes the transcript render `O(N)` instead of
    /// re-parsing every visible bubble's markdown on every frame. See
    /// [`TranscriptCache`].
    pub transcript_cache: TranscriptCache,
    /// Tool names the user chose to "always allow this session" via the
    /// approval modal's *Approve + remember* option. The interactive permission
    /// path consults this set before parking a modal: a remembered tool is
    /// auto-approved without re-prompting. In-memory + session-scoped — it is
    /// never persisted and resets when the app exits (a fresh [`App::new`]).
    pub session_allowed_tools: std::collections::HashSet<String>,
    /// Authorizations granted before their timeline row exists, by command.
    ///
    /// The ACP permission request carries the real tool-call id, so that path
    /// stamps the row directly. The `host/call` consent path does not: it
    /// answers the host with a synthetic `consent_<id>` and the row is created
    /// later, by the `ToolCall` render event, under the deduped provider id.
    /// Stamping the synthetic id there would invent a second row rather than
    /// mark the real one, so the grant is parked and claimed when the row
    /// appears.
    ///
    /// Keyed by the command text, not the tool name. The consent argument is a
    /// tool identifier (`run`) while the row's name is the ACP `title`, which
    /// is a human-facing label chosen by the agent, so the two are not the same
    /// string and keying on either one alone would silently never match. The
    /// command is the thing the person actually allowed and both sides carry it
    /// verbatim. Session-scoped and cleared on session load, like the allow and
    /// deny sets it is decided from.
    pub pending_command_authorizations:
        std::collections::HashMap<String, burin_tui_state::ToolAuthorization>,
    /// Commands the agent started in the background, each kept as one live
    /// row until a later call reports how it ended.
    pub(in crate::core) background_commands: crate::core::background_commands::BackgroundCommands,
    /// Tool names the user chose to reject for the rest of this session.
    /// Like remembered grants, these are process-local and cleared on session
    /// load so ACP `reject_always` semantics never leak across sessions.
    pub session_denied_tools: std::collections::HashSet<String>,
    /// Exact commands the person allowed for this session, as policy rules
    /// both approval cards read through the evaluator.
    pub session_command_rules: Vec<burin_tui_permissions::permission_policy::Rule>,
    /// Calls a person just allowed on their card, each answering that call's
    /// command gate once so one decision shows one card.
    pub card_approvals: Vec<CardApproval>,
    /// Session-scoped controls shared with the ACP host responder. The
    /// interactive binary replaces the default with the live responder's handle
    /// before the frame loop starts; tests can use the standalone default.
    pub host_session_controls: HostSessionControls,
    /// Optional input-thread pause flag. The interactive binary installs this
    /// so Ctrl+G can hand the TTY to `$EDITOR` without the background input
    /// reader consuming editor keystrokes. Tests leave it unset.
    pub input_pause: Option<Arc<AtomicBool>>,
    /// Serializes browser-based connected-service setup so two loopback OAuth
    /// callbacks cannot compete for user attention or progress presentation.
    pub connected_service_setup_in_progress: Arc<AtomicBool>,
    /// Project/user custom slash commands loaded from markdown prompt files in
    /// Burin, OpenCode, and Claude-compatible roots. Populated at startup by
    /// [`App::load_custom_commands`]; builtins always win, so none of these
    /// names collide with the static registry.
    pub custom_commands: Vec<burin_tui_commands::CustomSlashCommand>,
    /// Non-actionable startup diagnostics that should not occupy the default
    /// transcript, but are available on demand through `/doctor`.
    pub startup_diagnostics: Vec<String>,
    /// A prompt the user submitted that is waiting on its pre-turn Git
    /// checkpoint. Taking that checkpoint shells out to Git over the whole
    /// worktree, so it runs on a worker; the prompt is held here until the
    /// worker reports back. `Some` means the composer has already been cleared
    /// and no turn has started yet, so Esc discards this instead of cancelling
    /// a turn.
    pub pending_checkpoint_submission: Option<PendingCheckpointSubmission>,
    /// A stored message the person took back with Esc, until Harn has removed
    /// it from the history.
    pub(crate) prompt_take_back: Option<PendingCheckpointSubmission>,
    /// The message Harn confirmed is waiting for a turn.
    pub(crate) unanswered_message_id: Option<String>,
    /// The exact change list shown before an interactive checkpoint restore.
    pub(crate) pending_checkpoint_revert: Option<crate::commands::checkpoint::PendingRevert>,
    /// The ticket the last parked prompt was given. Bumped per submission so a
    /// checkpoint worker left running by an Esc cannot release a later prompt.
    pub last_prompt_checkpoint_ticket: u64,
    /// Sender handed to background work so it can post [`BackgroundUpdate`]s to
    /// the frame loop. Cloneable; commands call [`App::background_sender`].
    background_tx: UnboundedSender<BackgroundUpdate>,
    /// Receiver the frame loop drains. `run_core` `take()`s it once at startup;
    /// `None` thereafter. Lives on `App` so no call site needs a new argument.
    pub background_rx: Option<UnboundedReceiver<BackgroundUpdate>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ComposerMenuKind {
    SlashCommand,
    FileMention,
}

#[derive(Clone, Debug)]
pub struct ComposerMenu {
    pub kind: ComposerMenuKind,
    pub picker: ListPicker,
    pub mention_span: Option<MentionSpan>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FsApplyMode {
    Live,
    Staged,
}

impl FsApplyMode {
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "live" | "immediate" => Some(Self::Live),
            "staged" => Some(Self::Staged),
            _ => None,
        }
    }

    pub fn harn_mode(self) -> &'static str {
        match self {
            Self::Live => "immediate",
            Self::Staged => "staged",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Live => "live",
            Self::Staged => "staged",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingCredentialEntry {
    pub target: PendingCredentialTarget,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PendingCredentialTarget {
    Provider {
        provider: String,
    },
    ConnectedService {
        account: String,
        service: String,
    },
    McpClientSecret {
        server: mcp_config::McpHttpServerConfig,
    },
    SessionInput {
        spec: burin_tui_host::session_inputs::InputSpec,
        replace: bool,
        erase_clipboard: bool,
        paste_digest: Option<[u8; 32]>,
    },
}

impl PendingCredentialTarget {
    pub fn label(&self) -> String {
        match self {
            Self::Provider { provider } => provider.clone(),
            Self::ConnectedService { service, .. } => service.clone(),
            Self::McpClientSecret { server } => format!("MCP server {}", server.name),
            Self::SessionInput { spec, .. } => spec.name.clone(),
        }
    }
}

pub struct PendingSessionLoad {
    pub request_id: Option<u64>,
    pub session_id: String,
    pub label: String,
    pub buffered_events: Vec<RenderEvent>,
    pub after_load_anchor: Option<workspace_anchor::WorkspaceAnchorCommand>,
    /// When set, pin `parentSessionId` after the load adopts (fork lineage).
    pub parent_session_id: Option<String>,
}

pub struct SessionLoadCompletion {
    pub session_id: String,
    pub label: String,
    pub buffered_events: Vec<RenderEvent>,
    pub active_prompt: bool,
}

pub struct PendingSessionRecapRestore {
    pub request_id: Option<u64>,
    pub completion: SessionLoadCompletion,
}

pub enum SessionRecapRestoreResolution {
    Projected {
        session_id: String,
        label: String,
        active_prompt: bool,
        stats: burin_tui_state::SessionRecapProjectionStats,
    },
    ReplayFallback {
        completion: SessionLoadCompletion,
        reason: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PendingSteeringStatus {
    Queued,
    Accepted,
    Failed(String),
}

impl PendingSteeringStatus {
    pub fn label(&self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Accepted => "accepted",
            Self::Failed(_) => "failed",
        }
    }
}

/// A message sent to Harn as a delivery prompt while a turn ran, shown until
/// its turn ends so Enter never appears to swallow it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingSteeringMessage {
    pub request_id: u64,
    /// This client's id for the message; Harn answers with it on insertion.
    pub message_id: String,
    pub delivery: burin_tui_protocol::PromptDelivery,
    pub text: String,
    /// The mode shown when it was sent.
    pub mode: burin_tui_state::AgentMode,
    pub status: PendingSteeringStatus,
    /// The turn it was sent into ended before Harn inserted it. Harn still
    /// holds it: a steer no turn took, or a queued prompt, opens the next turn.
    pub turn_ended: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PendingModelConfigChange {
    Model {
        request_id: u64,
        change: Box<PendingModelSelection>,
    },
    ThoughtQueued(Box<PendingModelSelection>),
    Thought {
        request_id: u64,
        change: Box<PendingModelSelection>,
    },
    Effort {
        request_id: u64,
        friendly_name: String,
        reasoning_effort: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PendingModelSelection {
    resolved: model_catalog::ResolvedModel,
    label: String,
    reasoning_effort: Option<String>,
    previous_reasoning_effort: String,
    image_input_supported: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueuedForkToNewSessionLoad {
    pub session_id: String,
    /// ACP session id we forked out of — written as `parentSessionId` on the
    /// fork's conversation artifact (bc#5342).
    pub parent_session_id: Option<String>,
    pub reanchor: Option<workspace_anchor::WorkspaceAnchorCommand>,
    pub rewind_prompt: Option<String>,
}

mod approval;
mod canonical_fork;
mod command_response;
pub use command_response::{PendingCommandResponse, PlanMutationResponse};
pub(crate) mod folder_consent;
mod host_config;
mod mcp;
mod model_select;
mod notices;
mod open_chat;
mod overlays;
pub(crate) mod project_permissions;
mod prompt_deliveries;
mod queued_prompts;
pub(crate) mod rewind;
mod rewind_branches;
pub(super) mod route_suggestion;
mod saved_prompt;
pub mod session_control;
mod session_load;
mod session_picker;
mod turn;

// `impl App` is split across the sibling modules above by responsibility.
// This block keeps construction, the render entry point, and the shared
// command-response plumbing the others build on.
impl App {
    /// A fresh app: empty stores, idle runtime, host-resolved window.
    pub fn new() -> Self {
        Self::new_with_project_root(default_project_root())
    }

    /// A fresh app rooted at a project/workspace path.
    ///
    /// The host settings this needs are resolved by [`AppHostConfig`] before
    /// construction begins, not read out of the live process environment
    /// field by field while the struct is being built. Under `cfg(test)` the
    /// fixed profile is used, so a test that constructs an `App` cannot read
    /// a sibling test's environment mutation. See [`AppHostConfig`].
    pub fn new_with_project_root(project_root: impl Into<String>) -> Self {
        let config = if cfg!(test) {
            AppHostConfig::fixed()
        } else {
            AppHostConfig::resolve_from_host()
        };
        Self::new_with_host_config(project_root, config)
    }

    /// A fresh app rooted at a project path, with every host-resolved setting
    /// supplied by the caller.
    ///
    /// This is the constructor that owns the shape. The two above are the
    /// convenience wrappers that pick which profile to hand it.
    pub fn new_with_host_config(project_root: impl Into<String>, config: AppHostConfig) -> Self {
        // Record the same spelling the engine binds, or the sessions this app
        // seeds are unknown to Harn when it loads them.
        let project_root = burin_tui_util::paths::canonical_project_root(project_root.into())
            .to_string_lossy()
            .into_owned();
        // No model has been selected yet at construction; the catalog default
        // answers until `refresh_setup_guide` runs with the live selection.
        let setup_guide = load_setup_guide(&project_root, None);
        let input_history = burin_tui_util::input_history::load(
            &project_root,
            burin_tui_util::input_history::HISTORY_CAP,
        );
        let (background_tx, background_rx) = tokio::sync::mpsc::unbounded_channel();
        let lane = LaneState::new(
            config.lane_config,
            std::time::Instant::now(),
            std::path::Path::new(&project_root),
        );
        let mut app = Self {
            offline_demo: None,
            first_use_warm: None,
            project_root,
            purpose_labels_enabled: config.purpose_labels_enabled,
            timeline: config.timeline,
            harn_timeline: SessionTimelineStore::new(),
            runtime: RuntimeStore::new(),
            lane,
            turn_acc: TurnAccumulator::default(),
            turn_final_reply: None,
            turn_route: None,
            composer: Composer::new(),
            input_history,
            history_recall_cursor: None,
            history_recall_draft: None,
            composer_menu: None,
            ui: {
                // The persisted display preference is resolved by the host,
                // once, before construction. Nothing here or downstream reads
                // the file.
                let mut ui = UiStateStore::new();
                ui.set_density(config.density);
                ui.set_status_line_detail(config.status_line_detail);
                ui
            },
            scroll: FOLLOW_TRANSCRIPT_TAIL,
            spinner_frame: 0,
            visible_turns: config.visible_turns,
            tool_result_spool_threshold_bytes: config.tool_result_spool_threshold_bytes,
            session_id: None,
            monitor_delivery: Default::default(),
            signal_settings: config.signals,
            last_session_load_error: None,
            parent_session_id: None,
            persistence_state: ConversationPersistenceState::Unchecked,
            session_naming_attempted: false,
            settle_repaint_armed: false,
            notification_config: config.notification_config,
            model_children: None,
            workspace_checkpoint_on_new: false,
            terminal_focused: true,
            ready_indicator_active: false,
            session_control_rx: None,
            session_control: None,
            shown_chat: None,
            session_load_supported: true,
            image_input_supported: true,
            pending_session_load: None,
            pending_session_reset: None,
            pending_session_recap_restore: None,
            session_goal_clears: HashMap::new(),
            pending_command_responses: HashMap::new(),
            pending_model_config_change: None,
            queued_fork_to_new_session_load: None,
            queued_canonical_fork: None,
            rewind: rewind::RewindState::default(),
            queued_workspace_anchor_request: None,
            active_prompt_id: None,
            cancelled_prompt_receipts: Default::default(),
            ignore_late_turn_frames: false,
            stopped_tool_calls: std::collections::HashSet::new(),
            deferred_conversation_command: None,
            pending_steering: Vec::new(),
            prompt_deliveries: Default::default(),
            harn_opened_turn: None,
            turn_mode: burin_tui_state::AgentMode::default(),
            pending_session_control_steers: HashMap::new(),
            prompt_replacements: HashMap::new(),
            queued_prompt_resends: Vec::new(),
            stopped_messages: Vec::new(),
            command_line: None,
            typed_for: HashMap::new(),
            mid_turn_delivery: MidTurnDelivery::default(),
            queued_prompts: Vec::new(),
            theme: "auto".to_string(),
            accessibility_mode: AccessibilityMode::Auto,
            spend_ceiling_source: SpendCeilingSource::default(),
            settings_config_path: config.settings_config_path,
            policy_files: config.policy_files,
            accessible: false,
            mouse_capture: false,
            mouse_available: false,
            approval: None,
            waiting_approvals: Default::default(),
            keys_ignored_since: None,
            draft_behind_question: None,
            workspace_trust_prompted: false,
            github_login_can_be_offered: false,
            first_run_hosted_credential: false,
            first_run_asks_destination: false,
            awaits_folder_keys: false,
            model_suggestion: None,
            model_suggestion_providers: Vec::new(),
            model_after_privacy_restart: None,
            project_permissions: project_permissions::ProjectPermissions::default(),
            folder_consent: folder_consent::FolderConsent::default(),
            turn_ended_on_terminal_stop: false,
            approval_rung: default_interactive_rung(),
            approvals_answered: 0,
            standing_approval_hint_shown: false,
            fs_apply_mode: FsApplyMode::Live,
            plan_workspace: None,
            queued_plan_execution: None,
            active_skills: ActiveSkillStore::new(),
            skill_states: Vec::new(),
            picker: None,
            model_picker: None,
            overlay_return: None,
            setup_guide,
            overlay_data: OverlayData::default(),
            follow_up_suggestions: Vec::new(),
            mcp_picker_entries: Vec::new(),
            pending_mcp_catalog_request_id: None,
            pending_mcp_authorize_request_id: None,
            pending_mcp_callback_request_id: None,
            pending_credential_entry: None,
            session_inputs: Arc::default(),
            session_input_sync: SessionInputSync::default(),
            pending_session_timeline_query_request_id: None,
            pending_session_timeline_subscribe_request_id: None,
            queued_session_timeline_query: false,
            queued_session_timeline_subscribe: false,
            queued_mcp_auth: None,
            queued_mcp_catalog_refresh: false,
            should_quit: false,
            quit_store_cleanup: None,
            restart_harn_requested: false,
            restart_after_turn: false,
            trust_watch: None,
            reply_stopped_for: None,
            discarded_notice: String::new(),
            engine_privacy: None,
            pending_privacy_edit: None,
            prompt_held_until_ready: None,
            restart_harn_supported: true,
            transcript_cache: TranscriptCache::new(),
            session_allowed_tools: std::collections::HashSet::new(),
            session_denied_tools: std::collections::HashSet::new(),
            pending_command_authorizations: std::collections::HashMap::new(),
            session_command_rules: Vec::new(),
            card_approvals: Vec::new(),
            background_commands: Default::default(),
            host_session_controls: HostSessionControls::default(),
            input_pause: None,
            connected_service_setup_in_progress: Arc::new(AtomicBool::new(false)),
            custom_commands: Vec::new(),
            startup_diagnostics: Vec::new(),
            pending_checkpoint_submission: None,
            prompt_take_back: None,
            unanswered_message_id: None,
            pending_checkpoint_revert: None,
            last_prompt_checkpoint_ticket: 0,
            background_tx,
            background_rx: Some(background_rx),
        };
        // The field and the host controls are one decision. Publishing it here
        // keeps a fresh app's first turn on the rung the UI reports, rather
        // than on `HostSessionState`'s own `auto`/person default.
        app.set_approval_rung(app.approval_rung);
        app
    }

    /// A cloneable sender for background work to post [`BackgroundUpdate`]s back
    /// to the frame loop (e.g. an MCP sign-in reporting its progress).
    pub fn background_sender(&self) -> UnboundedSender<BackgroundUpdate> {
        self.background_tx.clone()
    }

    /// Discover project/user custom slash commands from markdown prompt files.
    /// Built-in collisions are skipped by the loader; their notices stay out of
    /// the default transcript and are shown on demand in `/doctor`.
    pub fn load_custom_commands(&mut self) {
        let home = burin_tui_util::paths::home_dir();
        let load = burin_tui_commands::load_custom_commands(
            std::path::Path::new(&self.project_root),
            home.as_deref(),
        );
        self.custom_commands = load.commands;
        self.record_startup_diagnostics(load.notices);
    }

    /// Record diagnostics for `/doctor`, skipping ones already recorded.
    ///
    /// Deduplicated because pipeline warnings feed this too: a handshake emits a
    /// bounded set of distinct findings, but a warning that repeats every turn
    /// would otherwise grow the report without adding to it. Nothing distinct is
    /// dropped, so the full list stays reachable.
    pub fn record_startup_diagnostics<I>(&mut self, diagnostics: I)
    where
        I: IntoIterator<Item = String>,
    {
        for message in diagnostics {
            let message = message.trim().to_string();
            if message.is_empty() || self.startup_diagnostics.contains(&message) {
                continue;
            }
            self.startup_diagnostics.push(message);
        }
    }

    pub fn begin_credential_entry(&mut self, provider: impl Into<String>) {
        self.pending_credential_entry = Some(PendingCredentialEntry {
            target: PendingCredentialTarget::Provider {
                provider: provider.into(),
            },
        });
        self.composer.clear();
        self.composer_menu = None;
    }

    pub fn begin_connected_service_credential_entry(
        &mut self,
        account: impl Into<String>,
        service: impl Into<String>,
    ) {
        self.pending_credential_entry = Some(PendingCredentialEntry {
            target: PendingCredentialTarget::ConnectedService {
                account: account.into(),
                service: service.into(),
            },
        });
        self.composer.clear();
        self.composer_menu = None;
    }

    pub fn cancel_credential_entry(&mut self) -> Option<String> {
        let pending = self.pending_credential_entry.take()?;
        self.composer.clear();
        self.composer_menu = None;
        Some(pending.target.label())
    }

    /// Borrow the stores as a [`ViewModel`] for one draw.
    pub fn view(&self) -> ViewModel<'_> {
        // One status-bar notice on the UI store; kind decides styling and lifetime.
        let notice = self.ui.notice().map(|notice| NoticeModel {
            text: notice.text.as_str(),
            kind: notice.kind,
            transcript_seq: notice.transcript_seq,
        });
        let selected_model = self.host_session_controls.selected_model();
        ViewModel {
            project_root: &self.project_root,
            timeline: &self.timeline,
            unanswered: self.unanswered_prompt().is_some(),
            harn_timeline: &self.harn_timeline,
            runtime: &self.runtime,
            context_headroom: crate::context_headroom::current_context_headroom(
                &self.project_root,
                &selected_model,
                self.runtime.context_token_breakdown(),
            ),
            composer: &self.composer,
            slash_input_known: slash_input_known(&self.composer, &self.custom_commands),
            scroll: self.scroll,
            spinner_frame: self.spinner_frame,
            visible_turns: self.visible_turns,
            notice,
            overlay: self.ui.overlay(),
            approval: self.approval.as_ref(),
            picker: self.picker.as_ref(),
            model_picker: self.model_picker.as_ref(),
            plan_workspace: self.plan_workspace.as_ref(),
            setup_guide: &self.setup_guide,
            overlay_data: &self.overlay_data,
            follow_up_suggestions: &self.follow_up_suggestions,
            composer_menu: self.composer_menu.as_ref(),
            theme: &self.theme,
            build_identity: view_build_identity(),
            session_id: self.session_id.as_deref(),
            model_label: if self.offline_demo.is_some() {
                "Offline demo".into()
            } else {
                selected_model_label(&self.project_root, &selected_model)
            },
            branch_position: self.branch_position(),
            session_load_supported: self.session_load_supported,
            pending_session_load_label: self
                .pending_session_load
                .as_ref()
                .map(|pending| pending.label.as_str())
                .or_else(|| {
                    self.pending_session_recap_restore
                        .as_ref()
                        .map(|pending| pending.completion.label.as_str())
                }),
            active_prompt_id: self.active_prompt_id,
            pending_steering: &self.pending_steering,
            active_skills: self.active_skills.items(),
            skill_states: &self.skill_states,
            now: std::time::Instant::now(),
            debug_enabled: self.ui.debug_enabled(),
            density: self.ui.density(),
            session_remembered_tool_count: self.session_allowed_tools.len()
                + self.session_denied_tools.len(),
            tool_result_spool_threshold_bytes: self.tool_result_spool_threshold_bytes,
            pending_mcp_catalog_request_id: self.pending_mcp_catalog_request_id,
            pending_mcp_authorize_request_id: self.pending_mcp_authorize_request_id,
            pending_mcp_callback_request_id: self.pending_mcp_callback_request_id,
            pending_credential_label: self.pending_credential_entry.as_ref().map(|pending| {
                match &pending.target {
                    PendingCredentialTarget::Provider { provider } => provider.as_str(),
                    PendingCredentialTarget::ConnectedService { service, .. } => service.as_str(),
                    PendingCredentialTarget::McpClientSecret { server } => server.name.as_str(),
                    PendingCredentialTarget::SessionInput { spec, .. } => spec.name.as_str(),
                }
            }),
            pending_session_timeline_query_request_id: self
                .pending_session_timeline_query_request_id,
            pending_session_timeline_subscribe_request_id: self
                .pending_session_timeline_subscribe_request_id,
            queued_mcp_catalog_refresh: self.queued_mcp_catalog_refresh,
            queued_session_timeline_query: self.queued_session_timeline_query,
            queued_session_timeline_subscribe: self.queued_session_timeline_subscribe,
            queued_mcp_auth: self
                .queued_mcp_auth
                .as_ref()
                .map(|auth| (auth.server.as_str(), auth.resource.as_str())),
            transcript_cache: &self.transcript_cache,
        }
    }

    pub fn apply_subagent_worker_update(&mut self, update: SubagentWorkerUpdate) -> bool {
        if self.ui.overlay() != Overlay::Subagents {
            return false;
        }
        if self
            .session_id
            .as_deref()
            .is_some_and(|session_id| session_id != update.session_id)
        {
            return false;
        }
        apply_worker_update_to_subagent_pane(&mut self.overlay_data.subagents, &update);
        true
    }

    pub fn record_subagent_handoff(&mut self, value: &Value) -> bool {
        let Some(handoff) = subagent_handoff_from_value(value) else {
            return false;
        };
        self.overlay_data.subagents.last_handoff = Some(handoff);
        true
    }

    pub fn track_command_response(&mut self, request_id: u64, response: PendingCommandResponse) {
        self.pending_command_responses.insert(request_id, response);
    }

    pub fn handle_command_response(&mut self, id: &Value, result: &Value) -> bool {
        let Some(request_id) = id.as_u64() else {
            return false;
        };
        let Some(pending) = self.pending_command_responses.remove(&request_id) else {
            return false;
        };
        match pending {
            PendingCommandResponse::SavePrompt {
                ticket,
                echoed_message_id,
                blocks,
            } => {
                let save = if result["saved"] == true {
                    self.unanswered_message_id = self
                        .sent_prompt_identity(&echoed_message_id)
                        .map(str::to_owned);
                    PromptSave::Stored
                } else {
                    PromptSave::No
                };
                super::actions::prompt_save_answered(self, ticket, save);
                if save == PromptSave::No {
                    self.prompt_refused_late(&echoed_message_id, &blocks);
                }
                true
            }
            PendingCommandResponse::TakeBackPrompt {
                ticket,
                echoed_message_id,
                blocks,
            } => {
                super::actions::finish_take_back(self, ticket, true);
                self.prompt_removed_late(&echoed_message_id, &blocks);
                true
            }
            PendingCommandResponse::ForkSession => {
                match session_id_from_restore_result(result) {
                    Some(session_id) => self.set_ui_notice(Some(format!("Forked conversation {session_id}."))),
                    None => self.set_ui_notice_sticky(Some("Could not confirm the fork: the runtime returned no child conversation identity.".to_string())),
                }
                true
            }
            PendingCommandResponse::CanonicalForkHistory(request) => {
                self.accept_canonical_fork_history(request, result);
                true
            }
            PendingCommandResponse::PlanMutation {
                action,
                session_id,
                document_id,
                expected_revision_id,
            } => {
                let document: Option<burin_tui_engine::PlanDocument> = result
                    .get("planDocument")
                    .cloned()
                    .and_then(|value| serde_json::from_value(value).ok());
                let Some(document) = document else {
                    self.set_ui_notice_sticky(Some(
                        "Could not decode Harn's canonical plan mutation result.".to_string(),
                    ));
                    return true;
                };
                let response_is_current = self.session_id.as_deref() == Some(session_id.as_str())
                    && document.document_id == document_id
                    && self.plan_workspace.as_ref().is_some_and(|workspace| {
                        workspace.document.document_id == document_id
                            && matches!(
                                workspace.document.current_revision.revision_id.as_str(),
                                revision
                                    if revision == expected_revision_id
                                        || revision == document.current_revision.revision_id
                            )
                    });
                if !response_is_current {
                    self.set_ui_notice_sticky(Some(
                        "Ignored a stale plan mutation response because its session, document, or base revision is no longer active."
                            .to_string(),
                    ));
                    return true;
                }
                let workspace = self
                    .plan_workspace
                    .as_mut()
                    .expect("current plan workspace checked above");
                workspace.accept_mutation_document(document);
                if action == PlanMutationResponse::ApproveAndExecute {
                    self.queued_plan_execution = Some(workspace.execution_prompt());
                }
                let notice = match action {
                    PlanMutationResponse::Edit => burin_tui_util::localization::translate(
                        "Saved a new canonical plan revision.",
                    ),
                    PlanMutationResponse::AddComment => burin_tui_util::localization::translate(
                        "Added the revision-bound plan comment.",
                    ),
                    PlanMutationResponse::ReopenComment => {
                        burin_tui_util::localization::translate("Reopened the plan comment.")
                    }
                    PlanMutationResponse::ApproveAndExecute => {
                        burin_tui_util::localization::translate(
                            "Approved the canonical plan revision; switching to agent mode.",
                        )
                    }
                };
                self.set_ui_notice(Some(notice.to_string()));
                true
            }
            PendingCommandResponse::RestoreToolCall { tool_call_id } => {
                if let Err(message) = self.present_tool_call_restore(&tool_call_id, result) {
                    self.set_ui_notice_sticky(Some(message));
                }
                true
            }
            PendingCommandResponse::RewindRestore { code_only } => {
                self.accept_rewind_restore(result, code_only);
                true
            }
            PendingCommandResponse::RewindFork {
                source_session_id,
                prompt,
            } => {
                self.note_rewind_fork_created(result);
                self.handle_switching_fork_result(
                    result,
                    source_session_id,
                    canonical_fork::ForkHandoff::Rewind(prompt),
                );
                true
            }
            PendingCommandResponse::ForkToNewSession {
                source_session_id,
                reanchor,
            } => {
                self.handle_switching_fork_result(
                    result,
                    source_session_id,
                    canonical_fork::ForkHandoff::Reanchor(reanchor),
                );
                true
            }
            other => {
                self.set_ui_notice(Some(other.render_success(result)));
                true
            }
        }
    }

    pub fn handle_command_error(
        &mut self,
        id: &Value,
        message: &str,
        data: Option<&Value>,
    ) -> bool {
        let Some(request_id) = id.as_u64() else {
            return false;
        };
        let Some(pending) = self.pending_command_responses.remove(&request_id) else {
            return false;
        };
        match pending {
            PendingCommandResponse::SavePrompt {
                ticket,
                echoed_message_id,
                blocks,
            } => {
                super::actions::prompt_save_answered(self, ticket, PromptSave::No);
                self.prompt_refused_late(&echoed_message_id, &blocks);
            }
            PendingCommandResponse::TakeBackPrompt { ticket, .. } => {
                super::actions::finish_take_back(self, ticket, false);
            }
            PendingCommandResponse::PlanMutation {
                session_id,
                document_id,
                ..
            } => {
                let current = data
                    .and_then(|data| data.get("currentRevisionId"))
                    .and_then(Value::as_str);
                if self.session_id.as_deref() == Some(session_id.as_str()) {
                    if let Some(workspace) = self.plan_workspace.as_mut().filter(|workspace| {
                        workspace.document.document_id == document_id && workspace.dirty
                    }) {
                        workspace.remote_changed_while_editing = current.is_some();
                    }
                }
                let suffix = current
                    .map(|revision| format!(" Current canonical revision: {revision}. Your local draft was preserved; copy it externally, then run `/session resume {session_id}` before retrying."))
                    .unwrap_or_default();
                self.set_ui_notice_sticky(Some(format!(
                    "Plan document mutation failed: {message}.{suffix}"
                )));
            }
            PendingCommandResponse::RewindRestore { .. } => self.reject_rewind_restore(message),
            PendingCommandResponse::RewindFork { .. } => {
                self.rewind_fork_failed(&format!("Could not fork the conversation: {message}."))
            }
            PendingCommandResponse::CanonicalForkHistory(request) if request.rewind.is_some() => {
                self.rewind_fork_failed(&format!("Could not read conversation history: {message}."))
            }
            other => self
                .set_ui_notice_sticky(Some(format!("{} failed: {message}", other.error_label()))),
        }
        true
    }
}

/// Build the first-run setup checklist for `project_root` against `selected`,
/// the session's live model selection.
///
/// The selection is passed rather than read out of `HARN_LLM_*`: that pair is
/// the export the runtime child inherits, and reading it back made the guide
/// answer from process-global state (bc#8870).
fn load_setup_guide(
    project_root: &str,
    selected: Option<&setup_guide::ActiveSelection>,
) -> setup_guide::SetupGuide {
    let mut guide = setup_guide::SetupGuide::load(project_root, selected);
    let Some(provider) = guide.missing_key_provider().map(str::to_string) else {
        return guide;
    };
    // Presence, not value: the guide only needs to know a key is stored, and
    // reading one raises a Keychain access dialog where listing accounts does
    // not.
    let stored = ProviderCredentialStore::new()
        .and_then(|store| store.has_credential(&provider))
        .unwrap_or(false);
    if stored {
        guide.mark_stored_provider_key(&provider);
    }
    guide
}

/// The project root `App::new` uses when the caller names none.
///
/// In production this is the process working directory, as it has always been.
///
/// Under `cfg(test)` it is a directory unique to this `App`. Turn persistence
/// writes `<project_root>/.harn/session-store.sqlite`, so a shared default made
/// every test in the process write ONE database inside the checkout. They
/// contended, the write failed, and the resulting notice overwrote whatever the
/// test under way was asserting on. That reported a UI fact for a database
/// conflict, which is bc#7927.
#[cfg(not(test))]
fn default_project_root() -> String {
    ".".to_string()
}

#[cfg(test)]
fn default_project_root() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let dir = test_project_parent().join(format!(
        "burin-tui-app-test-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::create_dir_all(&dir);
    dir.to_string_lossy().into_owned()
}

/// One parent for every default test project in this test process. An `App`
/// does not own its project root, so nothing removes a project when the app
/// drops; the parent is removed when the test process exits instead.
#[cfg(test)]
static TEST_PROJECT_PARENT: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();

#[cfg(test)]
fn test_project_parent() -> &'static std::path::Path {
    TEST_PROJECT_PARENT.get_or_init(|| {
        let parent = tempfile::Builder::new()
            .prefix("burin-tui-app-tests-")
            .tempdir()
            .expect("create test project parent")
            .keep();
        // SAFETY: registering a process-exit callback has no preconditions.
        #[cfg(unix)]
        unsafe {
            libc::atexit(remove_test_project_parent);
        }
        parent
    })
}

#[cfg(all(test, unix))]
extern "C" fn remove_test_project_parent() {
    if let Some(parent) = TEST_PROJECT_PARENT.get() {
        let _ = std::fs::remove_dir_all(parent);
    }
}

fn tool_result_spool_threshold_bytes_from_env() -> usize {
    tool_result_spool_threshold_bytes(
        std::env::var("BURIN_TUI_TOOL_RESULT_SPOOL_THRESHOLD_BYTES")
            .ok()
            .as_deref(),
    )
}

fn tool_result_spool_threshold_bytes(raw: Option<&str>) -> usize {
    match raw.and_then(|value| value.trim().parse::<usize>().ok()) {
        Some(0) => usize::MAX,
        Some(value) => value,
        None => DEFAULT_TOOL_RESULT_SPOOL_THRESHOLD_BYTES,
    }
}

pub(crate) fn workspace_anchor_method(
    request: &workspace_anchor::WorkspaceAnchorCommand,
) -> &'static str {
    match request {
        workspace_anchor::WorkspaceAnchorCommand::Roots => {
            burin_tui_protocol::method::HARN_SESSION_WORKSPACE_ROOTS
        }
        workspace_anchor::WorkspaceAnchorCommand::AddRoot { .. } => {
            burin_tui_protocol::method::HARN_SESSION_ADD_ROOT
        }
        workspace_anchor::WorkspaceAnchorCommand::Reanchor { .. } => {
            burin_tui_protocol::method::HARN_SESSION_REANCHOR
        }
    }
}

fn session_timeline_subscription_id(session_id: &str) -> String {
    let safe_session = session_id
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_') {
                ch
            } else {
                '_'
            }
        })
        .collect::<String>();
    format!("burin-tui-{safe_session}")
}

#[cfg(test)]
fn open_url(_url: &str) -> bool {
    false
}

#[cfg(not(test))]
fn open_url(url: &str) -> bool {
    #[cfg(target_os = "macos")]
    let mut command = std::process::Command::new("open");
    #[cfg(target_os = "linux")]
    let mut command = std::process::Command::new("xdg-open");
    #[cfg(target_os = "windows")]
    let mut command = {
        let mut command = std::process::Command::new("cmd");
        command.arg("/C").arg("start").arg("");
        command
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = url;
        return false;
    }
    command
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        // On Linux this can be the person's browser itself.
        .map(|child| burin_tui_util::started_programs::leave_alone(child.id()))
        .is_ok()
}

impl Default for App {
    fn default() -> Self {
        Self::new()
    }
}

/// The build-identity chip text for a [`ViewModel`]. In production this is the
/// real `v<version> <sha>` string. Under `cfg(test)` it collapses to empty so
/// header snapshots stay deterministic (the live git SHA/dirty flag would
/// otherwise churn every snapshot on every commit); the dedicated header tests
/// set the field explicitly to exercise the chip.
#[cfg(not(test))]
fn view_build_identity() -> &'static str {
    crate::build_info::build_identity()
}

#[cfg(test)]
fn view_build_identity() -> &'static str {
    ""
}
