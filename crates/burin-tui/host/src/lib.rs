//! `burin-tui-host` — the thin host adapter for the Rust TUI.
//!
//! Harn owns deterministic filesystem, git, process, search, scanner, and code
//! index behavior through `harn-hostlib`, installed by `burin-tui-engine`.
//! This crate stays on the ACP client boundary and answers only facts the
//! embedded runtime cannot self-serve: the active project root, project SKILL.md
//! catalog, runtime input echoed into the pipeline, final-result capture,
//! session listings, and permission decisions.

use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc, Mutex, OnceLock,
};

use burin_tui_external_actions::{
    load_managed_policy, load_user_policy, ManagedPolicy, UserPolicy,
};
use burin_tui_permissions::permission_policy::{ApprovalMode, ApprovalResolver, TrustLevel};
use burin_tui_protocol::{
    HostResponder, HostResponse, JSONRPC_INVALID_PARAMS, JSONRPC_METHOD_NOT_FOUND,
};
use burin_tui_util::{
    connected_services, json::str_field, paths, session_config::ConversationLanguage,
};
use serde_json::{json, Map, Value};

mod approval_policy;
pub mod control_client;
mod credential_builtins;
mod credentials;
mod directory_metadata;
mod env_diagnosis;
mod external_actions;
mod folders_builtins;
mod lsp_client;
mod lsp_registry;
mod mcp_secrets;
mod peer_coordination;
pub mod peer_message;
mod permission_consent;
mod pr_monitor;
mod presence_keeper;
mod presence_lease;
mod private_file_transaction;
mod project_builtins;
mod protected_profile;
mod review_files;
mod run_floor;
mod runtime_builtins;
pub mod session_control_endpoint;
pub mod session_inputs;
mod settings_builtins;
mod tool_surface;
mod workers;
mod workspace_builtins;

pub use workers::{WorkerEvent, WorkerEventHook, WorkerLaunchHook, WorkersConfig};

pub use credentials::{
    credential_file_paths, declare_burin_process, encrypted_file::FileKey,
    harn_secret_store_access, render_credential_listing, CredentialBackend, HarnSecretStoreAccess,
    ProviderCredentialStore,
};
pub use env_diagnosis::StartupGrounding;
pub use peer_coordination::{release_presence_lease, PeerCoordinationVerdict};
pub use project_builtins::project_files;
pub use protected_profile::ProtectedProfileManager;
pub use review_files::{FileState, LeftAlone, ReviewedFile};

pub use mcp_secrets::McpClientSecretStore;
pub(crate) use run_floor::{floor_denial_for_run, is_run_like_tool, permission_floor_denied};

const HEADLESS_HOST_SURFACE_JSON: &str = include_str!("../headless-host-surface.json");

fn headless_host_surface() -> &'static Value {
    static SURFACE: OnceLock<Value> = OnceLock::new();
    SURFACE.get_or_init(|| {
        serde_json::from_str(HEADLESS_HOST_SURFACE_JSON)
            .expect("headless host surface contract must be valid JSON")
    })
}

mod command_consent_policy;
pub use command_consent_policy::{CommandConsentPolicy, EscapingLabelPolicy};
mod permission_policy;
pub use permission_policy::{
    AskForwarder, ForwardedAsk, ForwardedDecision, PermissionFn, PermissionPolicy,
};

/// Configuration for the host adapter. The deterministic tool surface is not
/// configurable here; filesystem/git/process/index are Harn hostlib concerns.
#[derive(Debug, Clone, Default)]
pub struct HostConfig {
    pub session_inputs: Arc<session_inputs::SessionInputManager>,
    /// The permission policy for `session/request_permission`.
    pub permission_policy: PermissionPolicy,
    /// How a Burin command-policy consent request (`permission.request`) is
    /// answered. A separate question from `permission_policy`; see
    /// [`CommandConsentPolicy`].
    pub command_consent: CommandConsentPolicy,
    /// Invocation-scoped trust override; `None` preserves the ledger/default.
    pub explicit_workspace_trust: Option<TrustLevel>,
    /// Whether the resolved sandbox profile leaves the operator's own authority
    /// over paths outside the workspace intact.
    ///
    /// This is the APPROVAL half of the confinement choice, and it is a
    /// separate mechanism from the OS one. `--sandbox-profile unrestricted`
    /// documents that it "removes OS confinement AND workspace path scoping",
    /// but the approval policy never learned the profile: it is built from the
    /// project root, the approval mode and the trust ledger, so
    /// `allow_external_paths` stayed false and Harn refused an outside path
    /// with `no external root allows it` while the receipt reported
    /// `confinement: disabled` and operator authority on reads (bc#8365).
    ///
    /// Only a profile that scopes NO workspace paths sets this. `review` maps
    /// to `os_hardened`, which keeps that scoping, so it must not.
    pub external_path_authority: bool,
    /// Admitted read-only external roots for this invocation, never persisted.
    pub external_read_roots: Vec<String>,
    /// Whether this responder is attached to an interactive app session with a
    /// user at the keyboard. Headless keeps the no-human sentinel; interactive
    /// TUI sessions get an unavailable-UI sentinel instead of a false headless
    /// claim until a real `ask_user` prompt UI exists.
    pub interactive_user_present: bool,
    /// Whether `runtime.pipeline_input.dry_run` should be true for this session.
    pub dry_run: bool,
    /// Whether this session serves repository-only context. Headless/eval sets it.
    ///
    /// User skill catalogs come from the operator's machine, so admitting them
    /// makes the system prompt depend on the workstation instead of only the
    /// checkout. Projected as `runtime.pipeline_input.hermetic_context`; the
    /// Harn agent context profile owns what the bit suppresses.
    pub hermetic_context: bool,
    /// Extra non-canonical fields projected into `runtime.pipeline_input`.
    pub pipeline_input_overlay: Map<String, Value>,
    /// Session-local registry observation, reprojected through current user
    /// settings on each turn. Authentication success is never persisted here.
    pub connected_service_report: Option<burin_tui_util::connectors::ConnectStatusReport>,
    /// Test/CI override for credential storage. When unset, macOS uses the
    /// canonical `com.burin` Keychain service, Linux uses the Secret Service
    /// and Windows the Credential Manager under the same `com.burin` name, and
    /// `$XDG_CONFIG_HOME/burin/credentials.json` (or the platform fallback) is
    /// used only where no keyring is reachable.
    pub credential_store_path: Option<PathBuf>,
    /// Test override for the settings file `settings.*` reads and writes.
    /// When unset, `$BURIN_HOME/config.json` (or `~/.burin/config.json`).
    pub user_config_path: Option<PathBuf>,
    /// Effective user preference for consequential external effects. This is
    /// deliberately independent from the LLM call budget and tool auto mode.
    pub external_action_policy: UserPolicy,
    /// Optional organization/workspace envelope. It can only tighten user
    /// policy; evaluation is single-owned by `burin-tui-external-actions`.
    pub managed_external_action_policy: Option<ManagedPolicy>,
    /// Product-global local receipt ledger. When absent, external-action calls
    /// fail closed instead of writing into a project checkout.
    pub external_action_ledger_path: Option<PathBuf>,
    /// Encrypted product-global profile envelope. The encryption key remains
    /// in the native credential store and never enters pipeline input.
    pub protected_profile_path: Option<PathBuf>,
    /// The `workers.*` pool: its spend ceiling and where worktrees go.
    pub workers: workers::WorkersConfig,
    /// Whether this is the assistant, whose project access is the folders the
    /// person consented to (`folder_consent`). Each one is mounted into the
    /// session, named in the pipeline's workspace record, and is where its
    /// workers may start. A project session leaves it off.
    pub consented_folders: bool,
}

impl HostConfig {
    /// Attach Burin's local-first user/admin policy and global receipt ledger.
    /// Invalid user policy falls back to conservative defaults; an invalid
    /// managed envelope fails closed for external actions while leaving chat
    /// and research available.
    pub fn with_local_external_actions(mut self) -> Self {
        let Some(root) = paths::burin_home() else {
            self.managed_external_action_policy = Some(ManagedPolicy {
                disable_external_actions: true,
                policy_id: Some("burin-home-unavailable".to_string()),
                ..ManagedPolicy::default()
            });
            return self;
        };
        self.external_action_policy =
            load_user_policy(&root.join("config.json")).unwrap_or_default();
        self.pipeline_input_overlay.insert(
            "external_actions".to_string(),
            json!({
                "approval_mode": self.external_action_policy.approval_mode,
                "safety_reviewer": self.external_action_policy.safety_reviewer,
            }),
        );
        self.managed_external_action_policy =
            match load_managed_policy(&root.join("managed-policy.json")) {
                Ok(policy) => policy,
                Err(_) => Some(ManagedPolicy {
                    disable_external_actions: true,
                    policy_id: Some("invalid-local-managed-policy".to_string()),
                    ..ManagedPolicy::default()
                }),
            };
        self.external_action_ledger_path = Some(root.join("external-actions.sqlite"));
        self.protected_profile_path = Some(root.join("protected-profile.json.enc"));
        self
    }

    /// Project the connected services this session's agent may use.
    ///
    /// Harn's connector registry decides what is reachable; `config.json`
    /// carries only the user's explicit overrides. Resolving both here is what
    /// keeps the agent's tool surface agreeing with `harn connect status`
    /// however the connector was set up — through a Burin setup flow, the Harn
    /// CLI, or a manifest-declared environment variable (bc#6257).
    pub fn with_connected_services(mut self, project_root: &str) -> Self {
        self.connected_service_report = connected_services::read_registry_report(project_root);
        if self.connected_service_report.is_none() {
            let (enabled, services, unavailable) = connected_services::project_report(None);
            self.pipeline_input_overlay.insert(
                "connected_services".to_string(),
                json!({"enabled": enabled, "services": services, "unavailable": unavailable}),
            );
        }
        self
    }
}

/// The interactively-mutable LLM selection echoed into `runtime.pipeline_input`.
///
/// Shared (via [`HostSessionControls`]) between the responder and the TUI app so
/// a mid-session `/model` switch re-publishes the new model's context window —
/// Harn budgets auto-compaction from `selected_model_context_window`, so a stale
/// (or never-set) window risks transcript overflow on the next turn.
#[derive(Debug, Default, Clone)]
pub struct SelectedModel {
    pub provider: String,
    pub model: String,
    pub reasoning_effort: String,
    pub tool_format: String,
    pub context_window: Option<i64>,
}

impl SelectedModel {
    pub fn harn_selector(&self) -> Option<String> {
        (!self.provider.is_empty() && !self.model.is_empty())
            .then(|| format!("{}:{}", self.provider, self.model))
    }

    /// Provider and model, or `None` while the chat has no model.
    pub fn route(&self) -> Option<(String, String)> {
        let (provider, model) = (self.provider.trim(), self.model.trim());
        (!provider.is_empty() && !model.is_empty()).then(|| (provider.into(), model.into()))
    }
}

#[derive(Debug)]
struct HostSessionState {
    project_skills_enabled: AtomicBool,
    selected_model: Mutex<SelectedModel>,
    /// Live connected-service selection for the next turn. `None` preserves
    /// the startup overlay; once the product changes the durable setting, this
    /// becomes the authoritative projection without recycling the Harn
    /// supervisor or rebuilding the active session.
    connected_services: Mutex<Option<burin_tui_util::connectors::ConnectStatusReport>>,
    /// The run's ACP session id, published by the driver right after
    /// `session/new`. This is the ONE stable identity for the whole run, and it
    /// is what the concurrent-agent presence lease and peer mailbox are keyed on.
    /// Harn must not derive that identity itself: `harness.agent.current_id()`
    /// answers with the run's session at the start-gate but with a freshly minted
    /// per-turn uuid inside the post-turn callback, so a lease claimed at the gate
    /// could never be found again from a turn boundary.
    agent_session_id: Mutex<Option<String>>,
    /// Harn's ABANDONMENT RECORD for a run its terminal policy convicted of not
    /// doing the work (harn#7915): `{cause, natural_stop_reason,
    /// attempted_tool_calls, succeeded_tool_calls, last_rejection_category}`,
    /// reported by the pipeline through `runtime.set_abandonment`.
    ///
    /// It lives on the SHARED session state rather than on the responder so the
    /// interactive TUI and the headless driver read the same record from the
    /// same place. Harn's own tally is the authority: both surfaces could count
    /// tool-call events themselves, and two tallies that may disagree about
    /// whether a call succeeded is exactly the drift this avoids.
    ///
    /// `None` means the terminal policy did not convict this run, never that it
    /// was not checked.
    abandonment: Mutex<Option<Value>>,
    /// The PRODUCT-WRITTEN COMPLETION RECEIPT for this run, reported by the
    /// pipeline through `runtime.set_completion_receipt`.
    ///
    /// One object carrying what ended the run and what closed each acceptance
    /// row, written by the completion gate at its own decision. It exists so a
    /// reader stops rebuilding that answer: the eval used to recover the
    /// terminal cause by scanning a run record for words like `timeout`, which
    /// is a second implementation of a decision the product already made and
    /// which read an absent word as a voluntary finish.
    ///
    /// Held on the SHARED session state, like `abandonment`, so the interactive
    /// TUI and the headless driver read the same receipt rather than each
    /// deriving one.
    ///
    /// `None` means the completion gate never reached a decision this run. That
    /// is NOT the same as a decision that went against the run, which arrives
    /// here as a receipt whose `product_session.passed` is false.
    completion_receipt: Mutex<Option<Value>>,
    /// The CONTEXT-ASSEMBLY RECEIPT for the turn, reported by the pipeline
    /// through `runtime.set_context_assembly`.
    ///
    /// A census of what actually reached the model: each guidance file by path
    /// and size with whether the budget delivered it, each context layer's
    /// size, the tool-catalog counts, and the assembled system prompt's size.
    /// It exists because a reader auditing a run could otherwise only grep the
    /// session store for a filename and find nothing, and that zero is
    /// indistinguishable from the file never being read — the store keeps
    /// per-call accounting, never the assembled prompt.
    ///
    /// Carries sizes, never bodies. This value reaches the headless envelope,
    /// which is not a private prompt channel.
    ///
    /// `None` means no turn published one, which is what a binary built before
    /// this field, or a run that never assembled a prompt, both look like.
    context_assembly: Mutex<Option<Value>>,
    /// Monotonic invalidation token for the session-stable bootstrap cache
    /// (bc#5379): a long-lived host bumps it when a project instruction file
    /// changes, and the pipeline folds it into the `session_stable_blocks` cache
    /// key. Starts at 0, only ever incremented.
    project_config_seq: AtomicU64,
    /// Whether `/lane` is actively armed for this process. Projected into
    /// `runtime.pipeline_input.lane_mode` and used to product-arm the suite
    /// baseline verify flags (bc#5160) without mutating the durable flag cache.
    lane_mode: AtomicBool,
    /// The person's reply language, projected as `pipeline_input.user_language`.
    /// Held live so a mid-session `/language` reaches the next turn; `None` is
    /// English or no preference, which leaves the default prompt unchanged.
    user_language: Mutex<Option<ConversationLanguage>>,
    /// Live session approval mode, folded into each turn's `approval_policy`
    /// (bc#6486). Held here so a mid-session `/approve` reaches the next turn.
    approval_mode: Mutex<ApprovalMode>,
    /// Live session approval resolver: WHO answers a call the rule set above
    /// resolved to `ask`. Orthogonal to `approval_mode`, which only decides
    /// which calls get there. Projected as `approval_resolver` rather than
    /// folded into `approval_policy`, because Harn validates that document
    /// strictly and a resolver is not a rule.
    approval_resolver: Mutex<ApprovalResolver>,
    /// The text of the prompt that started the current turn, projected as
    /// `runtime.pipeline_input.task`. Held on the shared state so the
    /// interactive submit path, which holds only the controls handle, publishes
    /// it the same way the headless driver does. Left empty, the pipeline hands
    /// Harn a blank turn message, and Harn records no user turn for any prompt
    /// after a session's first (bc#9204).
    turn_task: Mutex<String>,
    /// The caller identity sent with that prompt, projected as
    /// `runtime.pipeline_input.task_message_id`. Harn echoes it back with the
    /// prompt's canonical history id, which a rewind forks before.
    turn_message_id: Mutex<Option<String>>,
    /// The mode the turn runs in, projected as `pipeline_input.chat_mode`. The
    /// app publishes one with every turn. Only headless runs leave it empty:
    /// they name a mode other than Agent in their own `selected_mode`.
    turn_mode: Mutex<Option<&'static str>>,
    /// What this run has spent so far, as the driver last priced it. The
    /// worker pool charges it against the same ceiling its workers reserve
    /// from, so the coordinator and its workers share one spend limit.
    run_spend_usd: Mutex<Option<f64>>,
    /// What the person typed into this client's composer for the current
    /// turn: the prompt that started it and any message typed while it ran.
    /// Never a template, a delivery from another client, or a turn Harn
    /// opened, so a path in it is the person's own words. Folder-list edits
    /// require the folder to appear here.
    typed_words: Mutex<Vec<String>>,
    /// A folder-list edit landed this turn; the client reconnects at the turn
    /// end so the session mounts the new list.
    folders_changed: AtomicBool,
    review: Mutex<review_files::ReviewFiles>,
}

impl Default for HostSessionState {
    fn default() -> Self {
        Self {
            project_skills_enabled: AtomicBool::new(true),
            selected_model: Mutex::new(SelectedModel::default()),
            connected_services: Mutex::new(None),
            abandonment: Mutex::new(None),
            completion_receipt: Mutex::new(None),
            context_assembly: Mutex::new(None),
            agent_session_id: Mutex::new(None),
            project_config_seq: AtomicU64::new(0),
            lane_mode: AtomicBool::new(false),
            user_language: Mutex::new(None),
            approval_mode: Mutex::new(ApprovalMode::Auto),
            approval_resolver: Mutex::new(ApprovalResolver::default()),
            turn_task: Mutex::new(String::new()),
            turn_message_id: Mutex::new(None),
            turn_mode: Mutex::new(None),
            run_spend_usd: Mutex::new(None),
            typed_words: Mutex::new(Vec::new()),
            folders_changed: AtomicBool::new(false),
            review: Mutex::default(),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct HostSessionControls {
    state: Arc<HostSessionState>,
}

impl HostSessionControls {
    /// Record the product-written completion receipt for this run. See
    /// [`HostSessionState::completion_receipt`].
    pub fn set_completion_receipt(&self, receipt: Option<Value>) {
        *self
            .state
            .completion_receipt
            .lock()
            .expect("completion receipt mutex poisoned") = receipt;
    }

    /// The product-written completion receipt for this run, or `None` when the
    /// completion gate never reached a decision. Cloned rather than taken so a
    /// surface can read it without racing another post-turn read.
    pub fn completion_receipt(&self) -> Option<Value> {
        self.state
            .completion_receipt
            .lock()
            .expect("completion receipt mutex poisoned")
            .clone()
    }

    /// Record the turn's context-assembly receipt. See
    /// [`HostSessionState::context_assembly`].
    pub fn set_context_assembly(&self, receipt: Option<Value>) {
        *self
            .state
            .context_assembly
            .lock()
            .expect("context assembly mutex poisoned") = receipt;
    }

    /// The turn's context-assembly receipt, or `None` when no turn published
    /// one. Cloned rather than taken so a surface can read it without racing
    /// another post-turn read.
    pub fn context_assembly(&self) -> Option<Value> {
        self.state
            .context_assembly
            .lock()
            .expect("context assembly mutex poisoned")
            .clone()
    }

    /// Record Harn's abandonment verdict for this run. See
    /// [`HostSessionState::abandonment`].
    pub fn set_abandonment(&self, record: Option<Value>) {
        *self
            .state
            .abandonment
            .lock()
            .expect("abandonment mutex poisoned") = record;
    }

    /// Harn's abandonment verdict for this run, or `None` when the terminal
    /// policy did not convict it. Cloned rather than taken so a surface can read
    /// it without racing another post-turn read.
    pub fn abandonment(&self) -> Option<Value> {
        self.state
            .abandonment
            .lock()
            .expect("abandonment mutex poisoned")
            .clone()
    }

    pub fn project_skills_enabled(&self) -> bool {
        self.state.project_skills_enabled.load(Ordering::Relaxed)
    }

    pub fn set_project_skills_enabled(&self, enabled: bool) {
        self.state
            .project_skills_enabled
            .store(enabled, Ordering::Relaxed);
    }

    /// The current session-stable bootstrap invalidation token (bc#5379),
    /// projected into `runtime.pipeline_input` as `project_config_seq`. Read once
    /// per turn assembly so the value a turn sees is stable for that turn.
    pub fn project_config_seq(&self) -> u64 {
        self.state.project_config_seq.load(Ordering::Relaxed)
    }

    /// Bump the monotonic `project_config_seq` when a project instruction file
    /// changes, so the next turn's `session_stable_blocks` cache key differs and
    /// the project-rules walk re-runs. Best-effort — a host without a watcher
    /// never bumps, leaving the value at 0 (edits then apply next session).
    pub fn bump_project_config_seq(&self) {
        self.state
            .project_config_seq
            .fetch_add(1, Ordering::Relaxed);
    }

    /// Publish whether standing `/lane` mode is active. Read fresh on every
    /// `runtime.pipeline_input` so Harn can arm session-start suite baseline
    /// attribution (bc#5160) for autonomous lanes only.
    pub fn set_lane_mode(&self, active: bool) {
        self.state.lane_mode.store(active, Ordering::Relaxed);
    }

    /// Whether standing `/lane` mode is active for this process.
    pub fn lane_mode(&self) -> bool {
        self.state.lane_mode.load(Ordering::Relaxed)
    }

    /// Publish the reply language the next turn's `pipeline_input` carries.
    pub fn set_user_language(&self, language: Option<ConversationLanguage>) {
        *self.state.user_language.lock().expect("user language") = language;
    }

    /// The live reply language. Read fresh per turn.
    pub fn user_language(&self) -> Option<ConversationLanguage> {
        *self.state.user_language.lock().expect("user language")
    }

    /// Publish the session approval mode so the next turn's `approval_policy`
    /// carries the matching mode overlay (bc#6486).
    pub fn set_approval_mode(&self, mode: ApprovalMode) {
        *self.state.approval_mode.lock().expect("approval mode") = mode;
    }

    /// The live session approval mode. Read fresh per turn.
    pub fn approval_mode(&self) -> ApprovalMode {
        *self.state.approval_mode.lock().expect("approval mode")
    }

    /// Publish who answers this session's `ask` decisions, so the next turn's
    /// loop installs the matching resolver.
    pub fn set_approval_resolver(&self, resolver: ApprovalResolver) {
        *self
            .state
            .approval_resolver
            .lock()
            .expect("approval resolver") = resolver;
    }

    /// The live session approval resolver. Read fresh per turn.
    pub fn approval_resolver(&self) -> ApprovalResolver {
        *self
            .state
            .approval_resolver
            .lock()
            .expect("approval resolver")
    }

    /// Publish the active LLM selection. Both the headless startup path and the
    /// interactive `/model` switch call this so `runtime.pipeline_input` always
    /// reflects the live model's context window without inventing a numeric
    /// sentinel when the selected route does not declare one.
    pub fn set_selected_model(
        &self,
        provider: impl Into<String>,
        model: impl Into<String>,
        context_window: impl Into<Option<i64>>,
        tool_format: Option<&str>,
    ) {
        self.set_selected_model_policy(provider, model, context_window, tool_format, None);
    }

    /// Publish the active model plus an explicit user-selected reasoning
    /// effort. `None` preserves Harn's catalog/runtime-owned automatic policy.
    pub fn set_selected_model_policy(
        &self,
        provider: impl Into<String>,
        model: impl Into<String>,
        context_window: impl Into<Option<i64>>,
        tool_format: Option<&str>,
        reasoning_effort: Option<&str>,
    ) {
        let mut slot = self
            .state
            .selected_model
            .lock()
            .expect("selected model mutex poisoned");
        slot.provider = provider.into();
        slot.model = model.into();
        slot.reasoning_effort = reasoning_effort.unwrap_or("").trim().to_string();
        slot.tool_format = tool_format.unwrap_or("").trim().to_string();
        slot.context_window = context_window.into();
    }

    /// Update only the explicit reasoning effort while preserving the active
    /// model and its runtime metadata. `None` returns the host projection to
    /// Harn-owned automatic policy.
    pub fn set_selected_reasoning_effort(&self, reasoning_effort: Option<&str>) {
        self.state
            .selected_model
            .lock()
            .expect("selected model mutex poisoned")
            .reasoning_effort = reasoning_effort.unwrap_or("").trim().to_string();
    }

    /// Publish what this run has spent so far. See [`HostSessionState::run_spend_usd`].
    pub fn publish_run_spend(&self, usd: f64) {
        *self
            .state
            .run_spend_usd
            .lock()
            .expect("run spend mutex poisoned") = Some(usd);
    }

    /// What this run has spent so far, or `None` before anything was priced.
    pub fn run_spend_usd(&self) -> Option<f64> {
        *self
            .state
            .run_spend_usd
            .lock()
            .expect("run spend mutex poisoned")
    }

    /// Snapshot the active LLM selection for projection into the pipeline input.
    pub fn selected_model(&self) -> SelectedModel {
        self.state
            .selected_model
            .lock()
            .expect("selected model mutex poisoned")
            .clone()
    }

    /// Publish the prompt that starts the next turn. See
    /// [`HostSessionState::turn_task`].
    pub fn set_turn_task(&self, task: impl Into<String>) {
        self.set_turn_prompt(task, None, None);
    }

    /// Publish the next turn's prompt with the caller identity Harn echoes and
    /// the mode the turn runs in.
    pub fn set_turn_prompt(
        &self,
        task: impl Into<String>,
        message_id: Option<String>,
        mode: Option<&'static str>,
    ) {
        *self.state.turn_mode.lock().expect("turn mode") = mode;
        *self
            .state
            .turn_task
            .lock()
            .expect("turn task mutex poisoned") = task.into();
        *self
            .state
            .turn_message_id
            .lock()
            .expect("turn message id mutex poisoned") = message_id;
    }

    pub fn turn_mode(&self) -> Option<&'static str> {
        *self.state.turn_mode.lock().expect("turn mode")
    }

    pub fn turn_message_id(&self) -> Option<String> {
        self.state
            .turn_message_id
            .lock()
            .expect("turn message id mutex poisoned")
            .clone()
    }

    /// Record text the person typed into the composer. `starts_turn` replaces
    /// the record; a message typed while a turn runs adds to it.
    pub fn note_typed_words(&self, text: &str, starts_turn: bool) {
        let mut words = self
            .state
            .typed_words
            .lock()
            .expect("typed words mutex poisoned");
        if starts_turn {
            words.clear();
        }
        words.push(text.to_string());
    }

    /// What the person typed for the current turn. See
    /// [`HostSessionState::typed_words`].
    pub fn typed_words(&self) -> Vec<String> {
        self.state
            .typed_words
            .lock()
            .expect("typed words mutex poisoned")
            .clone()
    }

    pub fn mark_folders_changed(&self) {
        self.state.folders_changed.store(true, Ordering::SeqCst);
    }

    /// Whether a folder-list edit landed since the last call.
    pub fn take_folders_changed(&self) -> bool {
        self.state.folders_changed.swap(false, Ordering::SeqCst)
    }

    /// The prompt text of the current turn, empty before the first prompt.
    pub fn turn_task(&self) -> String {
        self.state
            .turn_task
            .lock()
            .expect("turn task mutex poisoned")
            .clone()
    }

    /// Publish admission and callable/recovery facts from the same explicit
    /// registry report. No successful-authentication state is persisted.
    pub fn set_connected_service_report(
        &self,
        report: &burin_tui_util::connectors::ConnectStatusReport,
    ) -> Vec<String> {
        let (enabled, _, _) = connected_services::project_report(Some(report));
        *self
            .state
            .connected_services
            .lock()
            .expect("connected services mutex poisoned") = Some(report.clone());
        enabled
    }

    pub(crate) fn connected_services(
        &self,
    ) -> Option<burin_tui_util::connectors::ConnectStatusReport> {
        self.state
            .connected_services
            .lock()
            .expect("connected services mutex poisoned")
            .clone()
    }
}

/// ACP host responder for one Rust TUI session.
///
/// Cheap to construct; holds the project root, an injectable [`HostConfig`], and
/// a small interior-mutable slot for `runtime.set_result` capture. `respond` is
/// `&self` (the [`HostResponder`] contract), so mutable session facts use
/// `Mutex`.
#[derive(Debug)]
pub struct BurinHostResponder {
    /// Canonical absolute project root bound to this ACP session.
    project_root: PathBuf,
    config: HostConfig,
    controls: HostSessionControls,
    /// Captured `runtime.set_result` payload. The app reads it after a turn via
    /// [`BurinHostResponder::take_result`].
    result: Mutex<Option<Value>>,
    /// Captured `runtime.set_resolved_flags` payload — the RESOLVED flag map the
    /// pipeline actually applied this run (flag key -> resolved variant string).
    /// The eval harness reads this after a turn via
    /// [`BurinHostResponder::resolved_flags`] to assert the armed flags were
    /// genuinely reachable in the executing pipeline (a stale-pipeline binary that
    /// silently drops an armed flag is then caught instead of mis-scored as a
    /// model FAIL).
    resolved_flags: Mutex<Option<Value>>,
    /// Every answer to `permission.request`, in order. The reason names any
    /// risk label the run's envelope approved anyway (bc#9634), so the run
    /// receipt carries it instead of leaving it inside Harn.
    permission_verdicts: Mutex<Vec<Value>>,
    /// Captured `runtime.set_feature_audit` payload — the RUN FEATURE AUDIT TRAIL
    /// source (the layer-1 flag-eval records + layer-2 expected-active manifest) the
    /// pipeline reported this run when the `agent.feature_audit_trail` flag was ON.
    /// A reader (`harn run features` / the harness-debugger `feature_audit` MCP tool)
    /// audits it against the run's transcript firing signals post-run. `None` when the
    /// flag was OFF (the default) or the pipeline predates the emit site.
    feature_audit: Mutex<Option<Value>>,
    /// Concurrent-agent coordination state: the start-gate decision this run
    /// reached, and the thread keeping its presence lease alive (bc#6497).
    peer_coordination: peer_coordination::PeerCoordinationHost,
    /// Worker runs this session started. Dropped with the responder, which
    /// stops every worker still running.
    workers: workers::WorkerPool,
    /// The consented folders as of the last session bring-up: what Harn has
    /// mounted, so the pipeline's workspace record names exactly that.
    mounted_folders: Mutex<Vec<PathBuf>>,
    question_observer: Mutex<Option<QuestionObserver>>,
}

/// Presents a model's question without changing the host's answer policy.
#[derive(Clone)]
pub struct QuestionObserver(pub Arc<dyn Fn(&str) + Send + Sync>);

impl std::fmt::Debug for QuestionObserver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("QuestionObserver(..)")
    }
}

impl BurinHostResponder {
    /// Build a responder for `project_root` with headless-default config.
    pub fn new(project_root: impl Into<PathBuf>) -> Self {
        Self::with_config(project_root, HostConfig::default())
    }

    /// Build a responder with an explicit [`HostConfig`].
    pub fn with_config(project_root: impl Into<PathBuf>, config: HostConfig) -> Self {
        let root = project_root.into();
        let project_root = std::fs::canonicalize(&root).unwrap_or(root);
        let workers = workers::WorkerPool::new(config.workers.clone());
        if config.explicit_workspace_trust == Some(TrustLevel::Trusted) {
            burin_tui_util::workspace_trust::declare_trusted_for_run(
                &project_root.to_string_lossy(),
            );
        }
        BurinHostResponder {
            project_root,
            config,
            workers,
            controls: HostSessionControls::default(),
            result: Mutex::new(None),
            resolved_flags: Mutex::new(None),
            permission_verdicts: Mutex::new(Vec::new()),
            feature_audit: Mutex::new(None),
            peer_coordination: peer_coordination::PeerCoordinationHost::default(),
            mounted_folders: Mutex::new(Vec::new()),
            question_observer: Mutex::new(None),
        }
    }

    /// The folders this assistant session may use: the ledger's consented
    /// folders plus the folder it was launched in when the launch explicitly
    /// trusted it (`--project P --trust-workspace`). Headless has no consent
    /// card, so without the launch folder an assistant run could never start a
    /// worker in the project it was pointed at. Home stays refused either way.
    fn session_consented_folders(&self) -> Vec<PathBuf> {
        use burin_tui_permissions::permission_policy::folder_consent;
        let mut folders = folder_consent::consented_folders();
        if self.config.explicit_workspace_trust == Some(TrustLevel::Trusted) {
            let home = burin_tui_util::paths::home_dir();
            if let Ok(root) =
                folder_consent::admit_folder(&self.project_root.to_string_lossy(), home.as_deref())
            {
                if !folders.iter().any(|folder| root.starts_with(folder)) {
                    folders.push(root);
                }
            }
        }
        folders
    }

    /// The consented folders the session has mounted, in the person's order.
    pub fn mounted_folders(&self) -> Vec<PathBuf> {
        self.mounted_folders
            .lock()
            .expect("mounted folders mutex poisoned")
            .clone()
    }

    /// The canonical project root this responder serves.
    pub fn project_root(&self) -> &Path {
        &self.project_root
    }

    pub fn session_inputs(&self) -> Arc<session_inputs::SessionInputManager> {
        Arc::clone(&self.config.session_inputs)
    }

    pub fn session_controls(&self) -> HostSessionControls {
        self.controls.clone()
    }

    /// Seed the pipeline task echoed on `runtime.pipeline_input`.
    ///
    /// Delegates to the shared [`HostSessionControls`] slot, which the
    /// interactive submit path writes for every turn.
    pub fn set_task(&self, task: impl Into<String>) {
        self.controls.set_turn_task(task);
    }

    /// Seed the provider/model the pipeline reads from `runtime.pipeline_input`.
    /// An unknown context window remains absent from pipeline input.
    ///
    /// Delegates to the shared [`HostSessionControls`] slot so an interactive
    /// `/model` switch (which holds only the controls handle, not the responder)
    /// re-publishes the same fields without going stale.
    pub fn set_model(
        &self,
        provider: impl Into<String>,
        model: impl Into<String>,
        context_window: impl Into<Option<i64>>,
        tool_format: Option<&str>,
    ) {
        self.controls
            .set_selected_model(provider, model, context_window, tool_format);
    }

    /// Publish the run's ACP session id. See
    /// [`HostSessionControls::set_agent_session_id`].
    pub fn set_agent_session_id(&self, value: Option<String>) {
        self.controls.set_agent_session_id(value);
    }

    /// Who hears when a worker finishes or waits for an answer: the run that
    /// owns this responder, which wakes its coordinator with the event.
    pub fn set_worker_event_hook(&self, hook: Option<WorkerEventHook>) {
        self.workers.set_event_hook(hook);
    }

    pub fn set_question_observer(&self, observer: Option<QuestionObserver>) {
        *self
            .question_observer
            .lock()
            .expect("question observer lock") = observer;
    }

    /// Stop every worker this responder started and close the pool: the run's
    /// own stop reaches its workers before its paperwork, not after.
    pub fn stop_workers(&self) -> Value {
        self.workers.stop_all()
    }

    /// Whether this run's `workers.*` capability can start a worker.
    pub fn runs_workers(&self) -> bool {
        self.config.workers.available()
    }

    /// Take the captured `runtime.set_result` payload, if the pipeline set one.
    /// Clears the slot.
    pub fn take_result(&self) -> Option<Value> {
        self.result.lock().expect("result mutex poisoned").take()
    }

    /// Take every permission answer given so far, in order.
    pub fn take_permission_verdicts(&self) -> Vec<Value> {
        std::mem::take(
            &mut *self
                .permission_verdicts
                .lock()
                .expect("permission verdicts mutex poisoned"),
        )
    }

    /// The run's own spend ceiling less what its workers hold, or `None` when
    /// the run has no ceiling. The driver re-arms the live session to it, so
    /// the coordinator and its workers together stay under the one limit.
    pub fn coordinator_spend_ceiling_usd(&self) -> Option<f64> {
        self.workers.coordinator_ceiling_usd()
    }

    /// Observe the normalized reply during frame reduction without consuming it.
    pub fn peek_result(&self) -> Option<Value> {
        self.result.lock().expect("result mutex poisoned").clone()
    }

    /// The captured `runtime.set_resolved_flags` payload — the RESOLVED flag map
    /// (flag key -> resolved variant) the executing pipeline actually applied this
    /// run — if the pipeline pushed one. Cloned (not taken) so the driver can read
    /// it without racing other post-turn reads. `None` when the pipeline never
    /// reported a resolved-flags snapshot (e.g. a non-agent pipeline or a pipeline
    /// build predating the emit site).
    pub fn resolved_flags(&self) -> Option<Value> {
        self.resolved_flags
            .lock()
            .expect("resolved flags mutex poisoned")
            .clone()
    }

    /// The captured `runtime.set_feature_audit` payload — the RUN FEATURE AUDIT
    /// TRAIL source the pipeline reported this run, if the `agent.feature_audit_trail`
    /// flag was ON. Cloned (not taken) so the driver can read it without racing other
    /// post-turn reads. `None` when the flag was OFF (the default) or the pipeline
    /// build predates the emit site.
    pub fn feature_audit(&self) -> Option<Value> {
        self.feature_audit
            .lock()
            .expect("feature audit mutex poisoned")
            .clone()
    }

    /// The captured start-gate decision this run reached. See
    /// [`peer_coordination::PeerCoordinationHost::receipt`].
    pub fn peer_coordination(&self) -> Option<Value> {
        self.peer_coordination.receipt()
    }

    /// The host-owned capability manifest this responder advertises.
    pub fn capabilities(&self) -> Value {
        let mut supported = headless_host_surface()
            .get("supported")
            .cloned()
            .expect("headless host surface requires supported operations");
        supported
            .as_object_mut()
            .expect("supported capability map")
            .retain(|capability, _| self.offers(capability));
        supported
    }

    /// Whether this run offers a declared capability at all. The one owner
    /// of availability: `capabilities` and `manifest_has` both read it, so
    /// `host/has` never reports an op the manifest withholds.
    fn offers(&self, capability: &str) -> bool {
        match capability {
            "lsp" => self.has_available_lsp(),
            // A pool that would refuse every start is not offered at all.
            "workers" => self.config.workers.available(),
            "folders" => self.config.consented_folders,
            _ => true,
        }
    }

    fn workspace_is_trusted(&self) -> bool {
        !burin_tui_permissions::permission_policy::workspace_trust_denies_mutations(
            &self.project_root.to_string_lossy(),
            self.config.explicit_workspace_trust,
        )
    }

    fn has_available_lsp(&self) -> bool {
        lsp_registry::LspServerRegistry::for_project(
            &self.project_root,
            self.workspace_is_trusted(),
        )
        .has_available_server(&self.project_root)
    }

    /// Whether the manifest advertises `capability.op`.
    fn manifest_has(&self, capability: &str, op: &str) -> bool {
        let declared = headless_host_surface()
            .get("supported")
            .expect("supported capability map")
            .get(capability)
            .and_then(Value::as_array)
            .map(|ops| ops.iter().any(|o| o.as_str() == Some(op)))
            .unwrap_or(false);
        declared && self.offers(capability)
    }

    /// The mode a headless run names in its own input, read the way
    /// `mode_from_input` in the pipelines reads it. Empty means Agent.
    fn headless_mode(&self) -> &str {
        let input = &self.config.pipeline_input_overlay;
        let named = |key| input.get(key).filter(|value| !value.is_null());
        if named("plan_only").is_some_and(|plan| *plan != false) {
            return "plan";
        }
        named("selected_mode")
            .or_else(|| named("chat_mode"))
            .map_or("", |mode| mode.as_str().unwrap_or("unknown"))
    }

    /// Dispatch a `host/call` by its `name` (`"capability.op"`) and `args`.
    /// Unknown calls fail with a typed method-not-found response. Harn-side
    /// wrappers can catch that explicit unsupported state; `null` is reserved
    /// for operations whose successful contract actually permits it.
    fn dispatch_host_call(&self, params: &Value) -> HostResponse {
        let name = str_field(params, "name");
        let args = params.get("args").cloned().unwrap_or(Value::Null);
        let Some((capability, op)) = name.split_once('.') else {
            return unsupported_host_call(name);
        };
        if !self.manifest_has(capability, op) {
            return unsupported_host_call(name);
        }

        match capability {
            "credentials" => self.dispatch_credentials(op, &args),
            "session" => self.dispatch_session(op, &args),
            "session_inputs" => self.dispatch_session_inputs(op, &args),
            "settings" => self.dispatch_settings(op, &args),
            "folders" => self.dispatch_folders(op, &args),
            "interaction" => self.dispatch_interaction(op, &args),
            "lsp" => lsp_client::dispatch(
                op,
                &args,
                &self.project_root,
                self.config.explicit_workspace_trust,
            ),
            "permission" => {
                let response = permission_consent::dispatch(
                    op,
                    &args,
                    &self.config.permission_policy,
                    &self.config.command_consent,
                    &self.project_root,
                );
                if let HostResponse::Ok(verdict) = &response {
                    self.permission_verdicts
                        .lock()
                        .expect("permission verdicts mutex poisoned")
                        .push(verdict.clone());
                }
                response
            }
            "project" => self.dispatch_project(op, &args),
            "workspace" => self.dispatch_workspace(op, &args),
            "runtime" => self.dispatch_runtime(op, &args),
            "env" => self.dispatch_env(op, &args),
            "external_action" => self.dispatch_external_action(op, &args),
            "protected_profile" => self.dispatch_protected_profile(op, &args),
            "prmonitor" => pr_monitor::dispatch(op, &args, &self.project_root),
            "workers" => {
                // A worker changes files on its own. Looking at workers and stopping
                // them stays open: they run on when the chat leaves Agent mode.
                let mode = self
                    .controls
                    .turn_mode()
                    .unwrap_or_else(|| self.headless_mode());
                if !matches!(op, "list" | "status" | "stop")
                    && !matches!(mode.trim().to_ascii_lowercase().as_str(), "" | "agent")
                {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "workers can only be started and directed in Agent mode".into(),
                    };
                }
                let context = workers::StartContext {
                    project_root: &self.project_root,
                    model: self.controls.selected_model().harn_selector(),
                    explicit_trust: self.config.explicit_workspace_trust,
                    parent_spent_usd: self.controls.run_spend_usd().unwrap_or(0.0),
                    consented_folders: self
                        .config
                        .consented_folders
                        .then(|| self.session_consented_folders()),
                };
                match self.workers.dispatch(op, &args, context) {
                    Ok(value) => HostResponse::Ok(value),
                    Err(message) => HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message,
                    },
                }
            }
            _ => unsupported_host_call(name),
        }
    }

    /// Whether the folder a running turn asks about is trusted now. An answer
    /// for any other folder is "no", so that question is put again.
    fn dispatch_session(&self, op: &str, args: &Value) -> HostResponse {
        if op != "workspace_trusted" {
            return unsupported_host_call(&format!("session.{op}"));
        }
        let asked = std::fs::canonicalize(str_field(args, "root")).ok();
        let here = std::fs::canonicalize(&self.project_root).ok();
        HostResponse::Ok(Value::Bool(
            asked.is_some() && asked == here && self.workspace_is_trusted(),
        ))
    }

    fn dispatch_builtin_call(&self, params: &Value) -> HostResponse {
        let tool_name = str_field(params, "name");
        let tool_args = params
            .get("args")
            .and_then(Value::as_array)
            .and_then(|args| args.first())
            .cloned()
            .unwrap_or(Value::Null);
        let host_capability = match tool_name {
            "ask_user" => "interaction.ask",
            "lsp.references" => "lsp.references",
            _ => {
                return HostResponse::Err {
                    code: JSONRPC_METHOD_NOT_FOUND,
                    message: format!(
                        "host bridge tool '{tool_name}' is not implemented by BurinHostResponder"
                    ),
                };
            }
        };
        self.dispatch_host_call(&json!({ "name": host_capability, "args": tool_args }))
    }

    /// `env.host` — the one environment fact a host still owns.
    ///
    /// The profile, scan-runtime augmentation, and diagnosis moved into the
    /// shared Harn modules some time ago. The tool catalog and the scan
    /// followed them earlier: this responder used to answer both
    /// with an empty array, and an empty catalog is a legitimate state for a
    /// host that carries no tools, so the agent on this surface could never
    /// learn that a test runner existed and nothing looked wrong. Detection
    /// now lives in `lib/host/env-detect.harn`, projected from one registry,
    /// so neither operation is asked of a host at all.
    fn dispatch_env(&self, op: &str, _args: &Value) -> HostResponse {
        match op {
            "host" => HostResponse::Ok(json!(std::env::consts::OS)),
            _ => unsupported_host_call(&format!("env.{op}")),
        }
    }

    fn dispatch_interaction(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "ask" => {
                let observer = self
                    .question_observer
                    .lock()
                    .expect("question observer lock")
                    .clone();
                if let (Some(observer), Some(question)) =
                    (observer, args.get("question").and_then(Value::as_str))
                {
                    (observer.0)(question);
                }
                // Nobody can answer here: the interactive app takes questions
                // off the wire before they reach this responder.
                HostResponse::Ok(json!(
                    "No human is present in this headless run. Proceed best-effort with a reasonable assumption, and mention that assumption if it affects the result."
                ))
            }
            _ => unsupported_host_call(&format!("interaction.{op}")),
        }
    }

    /// Host-presentational startup facts (missing build manifest, dirty git
    /// checkout). The environment DIAGNOSIS itself is materialized by the
    /// shared `workspace/env.harn diagnose` pipeline action, not here.
    pub fn prepare_session_grounding(&self, _verify_command: &str) -> StartupGrounding {
        env_diagnosis::startup_advisory(&self.project_root)
    }

    fn unsupported_hostlib_method(method: &str) -> HostResponse {
        HostResponse::Err {
            code: JSONRPC_METHOD_NOT_FOUND,
            message: format!(
                "{method} is not implemented by BurinHostResponder; deterministic tools are served by harn-hostlib"
            ),
        }
    }
}

fn unsupported_host_call(name: &str) -> HostResponse {
    HostResponse::Err {
        code: JSONRPC_METHOD_NOT_FOUND,
        message: format!("host operation '{name}' is not supported by BurinHostResponder"),
    }
}

impl HostResponder for BurinHostResponder {
    fn respond(&self, method: &str, params: &Value) -> HostResponse {
        match method {
            "host/capabilities" => HostResponse::Ok(self.capabilities()),

            "host/call" => self.dispatch_host_call(params),

            "builtin_call" => self.dispatch_builtin_call(params),

            "host/has" => {
                let cap = str_field(params, "capability");
                let op = str_field(params, "op");
                HostResponse::Ok(Value::Bool(self.manifest_has(cap, op)))
            }

            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION => {
                let request = burin_tui_protocol::decode_permission_request(params);
                // Safety floor (always-on, mode-independent). A catastrophic
                // command is HARD-DENIED even when the active policy — including
                // headless AutoApprove and a user "always allow" grant — would
                // approve it. This is the same classifier the Swift host wires
                // into `handleProcessExec`; here it sits on the permission seam
                // because the Rust surface's `process.exec` executes inside
                // harn-hostlib, so this is the last Burin-owned chokepoint.
                if let Some(fields) = request.fields() {
                    if fields.tool_name.as_deref().is_some_and(is_run_like_tool) {
                        if let Some(reason) = fields.raw_input.as_ref().and_then(|raw_input| {
                            floor_denial_for_run(raw_input, &self.project_root)
                        }) {
                            return HostResponse::Ok(permission_floor_denied(&reason));
                        }
                    }
                }
                HostResponse::Ok(self.config.permission_policy.decide(&request))
            }

            "fs/read_text_file" | "fs/list_directory" | "fs/write_text_file" => {
                Self::unsupported_hostlib_method(method)
            }

            m if m.starts_with("terminal/") => HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: format!("{m} is not implemented by BurinHostResponder"),
            },

            "session/list" => {
                HostResponse::Ok(json!([{ "sessionId": "tui-session", "status": "active" }]))
            }

            other => HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: format!("host method '{other}' not implemented by BurinHostResponder"),
            },
        }
    }

    /// Expose the captured `runtime.set_result` slot through the trait so the
    /// generic interactive host-request pump reads the same post-dispatch value
    /// the headless driver reads via the inherent method. Slot body mirrors the
    /// inherent `take_result` above (kept because headless calls it on the
    /// concrete type without the trait in scope).
    fn take_result(&self) -> Option<Value> {
        self.result.lock().expect("result mutex poisoned").take()
    }

    /// The assistant mounts every consented folder its root does not already
    /// cover. Read from the ledger at each bring-up, so an edit to the list
    /// applies when the session next opens or reconnects.
    fn session_additional_directories(&self) -> Vec<String> {
        if !self.config.consented_folders {
            return Vec::new();
        }
        let folders = self.session_consented_folders();
        let mounted = folders
            .iter()
            .filter(|folder| !folder.starts_with(&self.project_root))
            .map(|folder| folder.to_string_lossy().into_owned())
            .collect();
        *self
            .mounted_folders
            .lock()
            .expect("mounted folders mutex poisoned") = folders;
        mounted
    }
}

#[cfg(test)]
mod credential_precedence_tests;
#[cfg(test)]
mod external_action_tests;
#[cfg(test)]
mod lane_mode_tests;
#[cfg(test)]
mod protected_profile_tests;
#[cfg(test)]
mod tests;
