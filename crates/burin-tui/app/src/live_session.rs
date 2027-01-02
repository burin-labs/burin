//! In-process Harn session bring-up for the interactive binary.
//!
//! `main` owns terminal takeover and the run loop. This module owns the
//! `session/new` / `session/load` handshake, the Load→New resume fallback,
//! and projecting that handshake onto [`App`].

use std::io::{IsTerminal, Write};

#[cfg(test)]
mod fresh_notices_tests;
#[cfg(test)]
mod review_recovery_tests;

use anyhow::{anyhow, Result};
use burin_host_core::first_run::FirstRunFacts;
use burin_tui_app::core::{
    active_prompt_from_restore_result, apply_render_event, session_id_from_restore_result, App,
    ApprovalReplyKind, PendingApproval, SessionLoadCompletion,
};
use burin_tui_engine::{
    bring_up, AcpAuthRequired, AcpClientTransport, BringUpConfig, BudgetConfig, ChannelTransport,
    EngineConfig, RenderEvent, StartupSessionRequest, WebSocketTransport, WebSocketTransportConfig,
};
use burin_tui_host::BurinHostResponder;
use burin_tui_render::{approval::ApprovalState, session_open_request};
use burin_tui_util::session_load_error::{notice_for_resume_fallback, SessionLoadNotice};
use serde_json::Value;
use tokio::sync::mpsc::UnboundedReceiver;

#[derive(Clone, Debug)]
pub(crate) struct TransportStartupConfig {
    pub(crate) llm_mock: burin_tui_engine::llm_mock::Mode,
    pub(crate) acp: Option<WebSocketTransportConfig>,
    pub(crate) pipeline: Option<String>,
    pub(crate) budget: BudgetConfig,
    pub(crate) project_root: String,
}

impl TransportStartupConfig {
    pub(crate) fn supports_harn_restart(&self) -> bool {
        self.acp.is_none()
    }

    pub(crate) fn start_transport(
        &self,
    ) -> Result<(
        Box<dyn AcpClientTransport>,
        Option<burin_tui_engine::ModelChildCapability>,
    )> {
        startup_transport(
            self.acp.clone(),
            self.pipeline.clone(),
            self.budget,
            &self.project_root,
            self.llm_mock.clone(),
        )
    }
}

pub(crate) struct SessionStartup {
    pub(crate) github_login_can_be_offered: bool,
    pub(crate) session_id: String,
    pub(crate) load_session_supported: bool,
    pub(crate) image_input_supported: bool,
    pub(crate) restore_result: Option<Value>,
    pub(crate) replay_events: Vec<RenderEvent>,
    pub(crate) active_prompt: bool,
    /// When `session/new` continues a prior ACP session (failed load/restart),
    /// the prior id written as conversation `parentSessionId` (bc#5342).
    pub(crate) parent_session_id: Option<String>,
}

pub(crate) struct LiveHarnSession {
    pub(crate) transport: Box<dyn AcpClientTransport>,
    /// The privacy limit it started with. `None` for a server Burin only joins.
    pub(crate) privacy: Option<burin_tui_util::privacy_profile::PrivacyProfile>,
    pub(crate) model_children: Option<burin_tui_engine::ModelChildCapability>,
    pub(crate) frames: UnboundedReceiver<String>,
    pub(crate) startup: SessionStartup,
}

pub(crate) struct StartupProgressLine {
    shown: bool,
}

impl StartupProgressLine {
    pub(crate) fn show(message: String) -> Self {
        if !std::io::stdout().is_terminal() {
            return Self { shown: false };
        }

        let mut stdout = std::io::stdout();
        let shown = write!(stdout, "\r\x1b[2K{message}")
            .and_then(|_| stdout.flush())
            .is_ok();
        Self { shown }
    }

    pub(crate) fn clear(&self) {
        if !self.shown {
            return;
        }

        let mut stdout = std::io::stdout();
        let _ = write!(stdout, "\r\x1b[2K");
        let _ = stdout.flush();
    }
}

pub(crate) fn startup_progress_message(
    config: &TransportStartupConfig,
    request: &StartupSessionRequest,
) -> String {
    let action = match request {
        StartupSessionRequest::New => "Starting Burin",
        StartupSessionRequest::Load { .. } => "Restoring Burin session",
    };
    let progress = if config.acp.is_some() {
        "connecting to your agent"
    } else {
        "preparing your session"
    };
    format!("{action}: {progress}...")
}

fn startup_transport(
    acp: Option<WebSocketTransportConfig>,
    pipeline: Option<String>,
    budget: BudgetConfig,
    project_root: &str,
    llm_mock: burin_tui_engine::llm_mock::Mode,
) -> Result<(
    Box<dyn AcpClientTransport>,
    Option<burin_tui_engine::ModelChildCapability>,
)> {
    match acp {
        Some(config) => Ok((
            Box::new(WebSocketTransport::connect_with_config(config)?),
            None,
        )),
        None => {
            let mut engine = EngineConfig::from_process_with_budget(project_root, budget)?;
            if !llm_mock.provider_io() {
                engine = engine.without_provider_credentials();
            }
            engine.llm_mock = llm_mock;
            let transport = ChannelTransport::spawn_with_config(pipeline, engine)?;
            let model_children = transport.model_child_capability();
            Ok((Box::new(transport), model_children))
        }
    }
}

pub(crate) async fn start_live_harn_session(
    config: &TransportStartupConfig,
    responder: &BurinHostResponder,
    project_root: &str,
    startup_request: StartupSessionRequest,
) -> Result<LiveHarnSession> {
    // Before the engine reads it: a change in between is noticed, not missed.
    let privacy = burin_tui_util::privacy_profile::load()
        .ok()
        .filter(|_| config.supports_harn_restart())
        .map(Option::unwrap_or_default);
    let (mut transport, model_children) = config.start_transport()?;
    let mut frames = transport
        .take_frames()
        .ok_or_else(|| anyhow!("engine frame receiver already taken"))?;
    let startup = bring_up_session(
        transport.as_ref(),
        &mut frames,
        responder,
        project_root,
        startup_request,
        config,
    )
    .await
    .map_err(|error| attach_auth_hint(error, config.acp.is_some()))?;
    Ok(LiveHarnSession {
        privacy,
        model_children,
        transport,
        frames,
        startup,
    })
}

/// Say how to supply credentials when an attached ACP server refuses the
/// session until the client authenticates (bc#6538). The key itself is never
/// part of the message.
fn attach_auth_hint(error: anyhow::Error, attached: bool) -> anyhow::Error {
    if !(attached && is_auth_refusal(&error)) {
        return error;
    }
    error.context(format!(
        "the ACP server needs its key: set {} or pass --acp-api-key",
        crate::startup_cli::BURIN_TUI_ACP_API_KEY_ENV
    ))
}

/// Whether the server refused the session until the client authenticates.
fn is_auth_refusal(error: &anyhow::Error) -> bool {
    error
        .chain()
        .any(|cause| cause.downcast_ref::<AcpAuthRequired>().is_some())
}

/// Bring up a session, falling back to `session/new` when a Load fails so a
/// restart / `--continue` never dead-ends. The new ACP session keeps a
/// `parentSessionId` link to the prior id so portal can group fragments
/// (bc#5342). Bare `New` requests are unchanged (no false-merge on cold boot).
pub(crate) async fn start_live_harn_session_resuming(
    config: &TransportStartupConfig,
    responder: &BurinHostResponder,
    project_root: &str,
    startup_request: StartupSessionRequest,
) -> Result<(LiveHarnSession, Option<SessionLoadNotice>)> {
    let prior_session_id = match &startup_request {
        StartupSessionRequest::Load { session_id } => Some(session_id.clone()),
        StartupSessionRequest::New => None,
    };
    match start_live_harn_session(config, responder, project_root, startup_request).await {
        Ok(session) => Ok((session, None)),
        Err(load_error) => {
            let Some(prior) = prior_session_id else {
                return Err(load_error);
            };
            // A server that wants a key refuses `session/new` for the same
            // reason. Falling back would bury the key instructions under a
            // second failure, or open an empty conversation (bc#6538).
            if is_auth_refusal(&load_error) {
                return Err(load_error);
            }
            let mut session =
                start_live_harn_session(config, responder, project_root, StartupSessionRequest::New)
                    .await
                    .map_err(|new_error| {
                        anyhow!(
                            "session/load failed ({load_error}); session/new fallback also failed ({new_error})"
                        )
                    })?;
            session.startup.parent_session_id = Some(prior.clone());
            let notice = notice_for_resume_fallback(&load_error.to_string());
            Ok((session, Some(notice)))
        }
    }
}

/// Drive the shared ACP bring-up (`initialize` + `session/new`-or-`session/load`)
/// to completion and project it onto the interactive surface's [`SessionStartup`].
/// The choreography lives in `burin_tui_engine::bring_up`; here we only decode
/// the restore result into the interactive session id + active-prompt flag using
/// the shared [`session_id_from_restore_result`] and [`active_prompt_from_restore_result`]
/// decoders.
///
/// Force ACP `code` so the default product Agent mode is not stuck under the
/// Harn `ask` read_only effect ceiling (which rejects `state:mutate` for
/// agent-sessions and aborts the first turn under v0.10.58+).
async fn bring_up_session(
    transport: &dyn AcpClientTransport,
    frames: &mut UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    startup_request: StartupSessionRequest,
    config: &TransportStartupConfig,
) -> Result<SessionStartup> {
    let brought = bring_up(
        transport,
        frames,
        responder,
        project_root,
        BringUpConfig {
            // Harn captures a file checkpoint at each prompt and attributes
            // each tool call's edits, so Esc-Esc rewind can restore code.
            workspace_checkpoint: config.acp.is_none(),
            request: startup_request,
            new_session_model: if config.acp.is_none() {
                responder
                    .session_controls()
                    .selected_model()
                    .harn_selector()
            } else {
                None
            },
            set_mode: Some("code".to_string()),
            // The interactive TUI hands its children the operator's whole
            // environment ON PURPOSE, and says so rather than omitting the
            // block. An operator driving their own editor expects the agent to
            // see the toolchain their shell exposes. The owned engine states
            // it as a granted policy naming every launcher variable, which is
            // also what lets the host's gh login reach `gh` alone; a remote
            // runtime declares inherited. bc#8690 scrubs the headless agent,
            // where the launching shell is an eval harness instead.
            environment_policy: Some(transport.session_environment_policy()),
        },
    )
    .await?;

    let mut brought = brought;
    if let (Some(result), Some(live_mode)) = (
        brought.restore_result.as_mut(),
        brought.session_mode_id.as_deref(),
    ) {
        record_live_mode_in_restore_result(result, live_mode);
    }

    let (session_id, active_prompt) = match &brought.restore_result {
        Some(result) => (
            session_id_from_restore_result(result).unwrap_or_else(|| brought.session_id.clone()),
            active_prompt_from_restore_result(result),
        ),
        None => (brought.session_id.clone(), false),
    };

    Ok(SessionStartup {
        session_id,
        github_login_can_be_offered: transport.github_login_can_be_offered(),
        load_session_supported: brought.load_session_supported,
        image_input_supported: brought.image_input_supported,
        restore_result: brought.restore_result,
        replay_events: brought.replay_events,
        active_prompt,
        parent_session_id: None,
    })
}

/// Overwrite the restore result's mode with the mode bring-up verified live.
///
/// The `session/load` result reports the mode the session had before bring-up
/// forced it to `code`, so a resumed view adopted `ask` while the live session
/// ran in `code` (bc#9208). The restored view reads its mode from this result
/// through `mode_from_restore_result`, so correcting the result keeps that one
/// reader.
fn record_live_mode_in_restore_result(result: &mut Value, live_mode: &str) {
    let Some(object) = result.as_object_mut() else {
        return;
    };
    let modes = object
        .entry("modes")
        .or_insert_with(|| serde_json::json!({}));
    if let Some(modes) = modes.as_object_mut() {
        modes.insert("currentModeId".to_string(), serde_json::json!(live_mode));
    }
}

/// Adopt a freshly opened (or restarted) Harn session.
///
/// `interactive` says whether a human is at a terminal that can answer a modal.
/// It decides only how the workspace-trust question is put — as a decision card
/// the user answers, or as a notice they read — never whether it is put at all.
/// Passed in rather than probed here so both shapes are reachable from a test.
pub(crate) fn apply_session_startup(app: &mut App, startup: SessionStartup, interactive: bool) {
    app.retire_pending_command_responses();
    let SessionStartup {
        github_login_can_be_offered,
        session_id,
        load_session_supported,
        image_input_supported,
        restore_result,
        replay_events,
        active_prompt,
        parent_session_id,
    } = startup;
    app.session_load_supported = load_session_supported;
    app.image_input_supported = image_input_supported;
    let restoring = restore_result.is_some();
    if let Some(result) = restore_result {
        app.adopt_loaded_session_snapshot(&session_id, &result);
    } else {
        app.session_id = Some(session_id);
        app.parent_session_id = None;
        // `session/new` has no restored request. Drop the prior session's
        // checkpoint before replay can supply one for this session.
        app.runtime.clear_context_token_breakdown();
        app.runtime.clear_inference_speed();
        app.reset_harn_timeline_for_active_session();
    }
    // Both branches settle the active session, and this function runs again on
    // a Harn restart, after the control endpoint is already bound. The adopt
    // branch refreshes on its own and a second call there is a no-op, but the
    // no-restore fallback is a separate identity mutation: a failed
    // `session/load` falls back to `session/new` here, and without this the
    // endpoint would keep answering for the session that failed to load.
    app.active_session_changed();
    app.refresh_branches();
    // New-after-failed-Load pins lineage onto the freshly minted session.
    if let Some(parent) = parent_session_id {
        app.parent_session_id = Some(parent);
    }
    // Surface a broken conversations root loudly at session open, before the
    // user does work they expect to be saved (bc#4480/#4488).
    app.initialize_session_persistence();
    if restoring {
        app.begin_session_recap_restore(SessionLoadCompletion {
            session_id: app.session_id.clone().expect("adopted restored session"),
            label: "saved conversation".into(),
            buffered_events: replay_events,
            active_prompt,
        });
    } else {
        for event in replay_events {
            apply_render_event(app, &event);
        }
        app.settle_loaded_session_replay(active_prompt);
        app.surface_unconfirmed_restore();
    }
    app.github_login_can_be_offered = github_login_can_be_offered;
    raise_workspace_trust_question(app, interactive);
    app.refresh_project_permissions();
}

/// Put the first-run setup question at session open, once: workspace trust,
/// and where model requests may run when a hosted route exists and no choice
/// is saved, together on one card.
///
/// Workspace trust is keyed by exact path, so opening a git worktree of a
/// trusted checkout starts a read-only session. Without this the first sign of
/// it is a denied tool call minutes into a turn, and the denial names no
/// mechanism — the founder dogfood session on 2026-08-31 ran that way to a
/// stopped turn.
///
/// Interactively this is a decision card, mirroring the macOS IDE's trust
/// alert. Otherwise it degrades to the notice, which is also what a user sees
/// after declining. Last in startup so it is not buried under replayed events,
/// and here rather than in `main` so a Harn restart re-checks the state — but
/// guarded so a restart does not re-ask a question already answered.
fn raise_workspace_trust_question(app: &mut App, interactive: bool) {
    let read_only = burin_tui_permissions::workspace_is_untrusted_read_only(&app.project_root);
    // Trust is asked only until it has an answer for this exact path, as the
    // IDE does; a folder left read-only on purpose gets the notice instead.
    let trust_pending = burin_tui_permissions::workspace_trust_pending(&app.project_root);
    // A restart that applied a destination finds it saved and does not re-ask.
    // An unreadable profile counts as saved: it is repaired, never re-asked.
    let facts = FirstRunFacts {
        trust_pending,
        hosted_credential: app.first_run_hosted_credential,
        destination_saved: !matches!(burin_tui_util::privacy_profile::load(), Ok(None)),
    };
    if !trust_pending && !facts.destination_pending() {
        if read_only && !app.workspace_trust_prompted {
            app.workspace_trust_prompted = true;
            app.announce_workspace_trust_state(true);
        }
        if interactive {
            app.offer_session_open_followups();
        }
        return;
    }
    // A mounted card would displace an approval already waiting on a reply, and
    // an unanswered waitpoint hangs the turn. The notice still lands.
    if !interactive || app.workspace_trust_prompted || app.card_must_wait() {
        if trust_pending {
            app.announce_workspace_trust_state(true);
        }
        return;
    }
    let Some((request, default)) = session_open_request(&app.project_root, facts) else {
        return;
    };
    app.workspace_trust_prompted = true;
    app.approval = Some(PendingApproval {
        request,
        state: ApprovalState::with_selected(default),
        // Client-originated: no Harn waitpoint behind it. The sentinel
        // `request_id` routes the answer locally.
        wire_id: Value::Null,
        reply_kind: ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_engine::Transport;

    #[tokio::test]
    async fn attached_startup_leaves_model_selection_with_the_server() {
        let env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_HOME",
            "HARN_PROJECT_ROOT",
            "HARN_STATE_DIR",
        ]);
        let project = tempfile::tempdir().unwrap();
        let root = project.path().to_str().unwrap();
        env.set("BURIN_HOME", project.path().join("home"));
        env.set("HARN_PROJECT_ROOT", root);
        env.set("HARN_STATE_DIR", project.path().join("state"));
        let responder = BurinHostResponder::new(project.path());
        responder.session_controls().set_selected_model(
            "unavailable-on-server",
            "local-choice",
            None,
            None,
        );
        let mut transport = ChannelTransport::spawn_with_config(
            None,
            EngineConfig::default()
                .with_project_root(root)
                .without_provider_credentials(),
        )
        .unwrap();
        let mut frames = transport.take_frames().unwrap();
        let mut config = TransportStartupConfig {
            acp: Some(WebSocketTransportConfig {
                url: "ws://127.0.0.1:8789/acp".into(),
                api_key: None,
            }),
            pipeline: None,
            budget: BudgetConfig::default(),
            project_root: root.into(),
            llm_mock: Default::default(),
        };
        let attached = bring_up_session(
            &transport,
            &mut frames,
            &responder,
            root,
            StartupSessionRequest::New,
            &config,
        )
        .await
        .expect("attached startup must preserve the server's default model");
        assert!(!attached.session_id.is_empty());

        config.acp = None;
        let local = bring_up_session(
            &transport,
            &mut frames,
            &responder,
            root,
            StartupSessionRequest::New,
            &config,
        )
        .await;
        let error = local
            .err()
            .expect("a local model pin must still be validated");
        assert!(format!("{error:#}").contains("invalid_model"), "{error:#}");
    }

    #[test]
    fn an_attach_auth_refusal_names_how_to_supply_the_key() {
        let refusal = || {
            anyhow::Error::new(AcpAuthRequired {
                methods: vec!["api-key".to_string()],
            })
            .context("session/new round-trip")
        };
        let rendered = format!("{:#}", attach_auth_hint(refusal(), true));
        assert!(rendered.contains("BURIN_TUI_ACP_API_KEY"), "{rendered}");
        assert!(rendered.contains("--acp-api-key"), "{rendered}");
        assert!(rendered.contains("accepted methods: api-key"), "{rendered}");
        // The in-process runtime has no key to supply, and other failures keep
        // their own message.
        let local = format!("{:#}", attach_auth_hint(refusal(), false));
        assert!(!local.contains("--acp-api-key"), "{local}");
        let other = format!("{:#}", attach_auth_hint(anyhow!("engine exited"), true));
        assert_eq!(other, "engine exited");
    }
    use burin_tui_state::{ContextTokenBreakdown, MessageRole};
    use burin_tui_util::session_catalog::{
        canonical_session_store_path, conversations_dir, load_project_sessions,
    };

    #[test]
    fn a_resumed_view_shows_the_mode_bring_up_verified_not_the_stale_load_mode() {
        // bc#9208: the load result said `ask`, bring-up then forced `code`,
        // and the resumed view showed `ask`.
        let mut result = serde_json::json!({
            "sessionId": "sess-1",
            "modes": {"currentModeId": "ask", "availableModes": []},
        });
        record_live_mode_in_restore_result(&mut result, "code");
        assert_eq!(result["modes"]["currentModeId"], serde_json::json!("code"));
        assert_eq!(result["modes"]["availableModes"], serde_json::json!([]));

        let mut bare = serde_json::json!({"sessionId": "sess-2"});
        record_live_mode_in_restore_result(&mut bare, "code");
        assert_eq!(bare["modes"]["currentModeId"], serde_json::json!("code"));
    }

    #[test]
    fn restored_startup_uses_the_same_recap_as_the_session_picker() {
        let root = tempfile::tempdir().unwrap();
        let env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
            "BURIN_HOME",
            "HARN_STATE_DIR",
        ]);
        env.set("BURIN_TESTING", "1");
        env.set("BURIN_WORKSPACE_TRUST_PATH", root.path().join("trust.json"));
        env.set("BURIN_HOME", root.path().join("home"));
        env.set("HARN_STATE_DIR", root.path().join("state"));
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        apply_session_startup(
            &mut app,
            SessionStartup {
                github_login_can_be_offered: false,
                session_id: "saved-session".into(),
                load_session_supported: true,
                image_input_supported: true,
                restore_result: Some(serde_json::json!({"sessionId": "saved-session"})),
                replay_events: vec![RenderEvent::AgentMessageChunk {
                    session_id: "saved-session".into(),
                    text: "Stale replay answer".into(),
                }],
                active_prompt: false,
                parent_session_id: None,
            },
            false,
        );
        assert!(app.pending_session_recap_restore.is_some());
        assert!(!app
            .timeline
            .messages()
            .any(|message| message.text.contains("Stale replay")));
        let (transport, mut requests) = ChannelTransport::for_test();
        assert!(app
            .request_queued_session_recap_query(&transport)
            .unwrap()
            .is_none());
        let request = requests.try_recv().expect("startup must request the recap");
        assert_eq!(request["method"], "harn.session_recap.query");
        assert_eq!(request["params"]["sessionId"], "saved-session");
        apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: request["id"].clone(),
                result: serde_json::json!({"state": "available", "snapshot": {
                    "schemaVersion": 1, "sessionId": "saved-session",
                    "query": {"sessionId": "saved-session", "runId": null, "turnId": null, "fromEventId": null, "limit": null},
                    "cursor": {"lastEventId": 6, "nextEventId": null},
                    "coverage": {"scanned": 6, "matched": 6, "pending": 0, "unassigned": 0, "truncated": false},
                    "source": {"firstEventId": 1, "lastEventId": 6, "events": []},
                    "contentHash": "sha256:content", "projectionHash": "sha256:projection",
                    "turns": [{
                        "turnId": "turn-1", "runId": "run-1", "state": "complete",
                        "prompts": [{"text": "Saved prompt", "sourceEventId": 1}],
                        "iterations": [{
                            "iteration": 1, "state": "incomplete", "assistantText": [],
                            "tools": [{
                                "toolCallId": "opaque-call", "toolName": "run", "state": "completed",
                                "callObserved": true, "resultObserved": true,
                                "input": {"argv": ["ls", "-la"]},
                                "output": "[result of run]\nRecorded output\n[end of run result]\n",
                                "verification": null, "sourceEventIds": [2, 3]
                            }, {
                                "toolCallId": "failed-call", "toolName": "run", "state": "completed",
                                "callObserved": true, "resultObserved": true,
                                "input": {"command": "false"},
                                "output": {"schema": "harn.agent_tool_handler_result.v2", "ok": true, "text": "", "data": {"command_status": "failed", "run_outcome": {"exit_code": 1}}},
                                "verification": null, "sourceEventIds": [4, 5]
                            }], "plans": [], "progress": [], "sourceEventIds": [2, 3, 4, 5]
                        }],
                        "terminal": {"state": "complete", "finalStatus": "cancelled", "stopReason": "cancelled", "kind": "user_cancelled", "owner": "user", "reason": "cancelled", "sourceEventId": 6},
                        "sourceEventIds": [1, 2, 3, 4, 5, 6]
                    }], "extensions": {}
                }}),
            },
        );
        assert!(app.pending_session_recap_restore.is_none());
        assert!(app
            .timeline
            .messages()
            .any(|message| message.text == "Saved prompt"));
        assert!(!app
            .timeline
            .messages()
            .any(|message| message.text.contains("Stale replay")));
        assert!(app.timeline.items().iter().any(|item| matches!(&item.kind,
            burin_tui_state::TimelineKind::Notice(notice) if notice.text == "Turn cancelled."
                && notice.code.as_deref() == Some(burin_tui_state::BURIN_TURN_CANCELLED_CODE))));
        assert_eq!(app.ui.notice().unwrap().text, "Session restored.");
        let opaque = app.timeline.tool_call("opaque-call").unwrap();
        assert_eq!(opaque.input_preview.as_deref(), Some("ls -la"));
        assert!(opaque.output_preview.is_none());
        assert!(opaque
            .detail_preview
            .as_deref()
            .unwrap()
            .contains("Recorded output"));
        assert_eq!(opaque.duration(), None);
        let failed = app.timeline.tool_call("failed-call").unwrap();
        assert_eq!(failed.status, burin_tui_state::ToolStatus::Error);
        assert!(failed
            .output_preview
            .as_deref()
            .unwrap()
            .starts_with("Exit 1"));
        assert!(!app.timeline.items().iter().any(|item| matches!(&item.kind,
            burin_tui_state::TimelineKind::Notice(notice) if notice.text.contains("Iteration"))));
    }

    #[test]
    fn a_resumed_conversation_shows_each_replayed_prompt_before_its_answer() {
        // bc#9208: `--continue` resumed the right session and showed an empty
        // conversation because replayed prompts were never drawn.
        let root = tempfile::tempdir().expect("tempdir");
        let env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        env.set("BURIN_TESTING", "1");
        env.set(
            "BURIN_WORKSPACE_TRUST_PATH",
            root.path().join("workspace-trust.json"),
        );
        let prompt = |text: &str| RenderEvent::ReplayedUserMessage {
            session_id: "sess-resume".to_string(),
            text: text.to_string(),
            history_source_event_id: None,
        };
        let answer = |text: &str| RenderEvent::AgentMessageChunk {
            session_id: "sess-resume".to_string(),
            text: text.to_string(),
        };
        let startup = SessionStartup {
            github_login_can_be_offered: false,
            session_id: "sess-resume".to_string(),
            load_session_supported: true,
            image_input_supported: true,
            restore_result: None,
            replay_events: vec![
                prompt("Fix the parser."),
                answer("Fixed it."),
                prompt("Now add a test."),
                answer("Added one."),
                // Killed mid-call: the call was replayed without its result.
                RenderEvent::ToolCall {
                    session_id: "sess-resume".to_string(),
                    tool_call_id: "call-cut-off".to_string(),
                    tool_name: "read".to_string(),
                    raw_input: None,
                },
            ],
            active_prompt: false,
            parent_session_id: None,
        };

        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        apply_session_startup(&mut app, startup, false);

        let transcript: Vec<(MessageRole, String)> = app
            .timeline
            .messages()
            .filter(|message| message.role != MessageRole::System)
            .map(|message| (message.role, message.text.clone()))
            .collect();
        assert_eq!(
            transcript,
            vec![
                (MessageRole::User, "Fix the parser.".to_string()),
                (MessageRole::Assistant, "Fixed it.".to_string()),
                (MessageRole::User, "Now add a test.".to_string()),
                (MessageRole::Assistant, "Added one.".to_string()),
            ]
        );
        let cut_off = app
            .timeline
            .tool_calls()
            .find(|entry| entry.id == "call-cut-off")
            .expect("the replayed call has a row");
        assert_eq!(
            cut_off.status,
            burin_tui_state::ToolStatus::Interrupted,
            "an idle resumed session must not show a call still running"
        );
    }

    /// A rewind restore whose reply is lost to a reconnect may have written
    /// files. Reloading the saved session clears the transcript and notices,
    /// so the warning must be shown after the reload has settled.
    #[test]
    fn a_reconnect_that_loses_a_restore_reply_still_warns_after_the_reload() {
        let root = tempfile::tempdir().unwrap();
        let env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
            "BURIN_HOME",
            "HARN_STATE_DIR",
        ]);
        env.set("BURIN_TESTING", "1");
        env.set("BURIN_WORKSPACE_TRUST_PATH", root.path().join("trust.json"));
        env.set("BURIN_HOME", root.path().join("home"));
        env.set("HARN_STATE_DIR", root.path().join("state"));
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.track_command_response(
            41,
            burin_tui_app::core::PendingCommandResponse::RewindRestore { code_only: false },
        );
        let warned = |app: &App| {
            app.timeline
                .messages()
                .filter(|message| {
                    message
                        .text
                        .starts_with("Burin couldn't confirm whether files were restored")
                })
                .count()
        };

        apply_session_startup(
            &mut app,
            SessionStartup {
                github_login_can_be_offered: false,
                session_id: "saved-session".into(),
                load_session_supported: true,
                image_input_supported: true,
                restore_result: Some(serde_json::json!({"sessionId": "saved-session"})),
                replay_events: Vec::new(),
                active_prompt: false,
                parent_session_id: None,
            },
            false,
        );
        let (transport, mut requests) = ChannelTransport::for_test();
        assert!(app
            .request_queued_session_recap_query(&transport)
            .unwrap()
            .is_none());
        let request = requests.try_recv().expect("startup must request the recap");
        apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: request["id"].clone(),
                result: serde_json::json!({"state": "available", "snapshot": {
                    "schemaVersion": 1, "sessionId": "saved-session",
                    "query": {"sessionId": "saved-session", "runId": null, "turnId": null, "fromEventId": null, "limit": null},
                    "cursor": {"lastEventId": 0, "nextEventId": null},
                    "coverage": {"scanned": 0, "matched": 0, "pending": 0, "unassigned": 0, "truncated": false},
                    "source": {"firstEventId": null, "lastEventId": null, "events": []},
                    "contentHash": "sha256:content", "projectionHash": "sha256:projection",
                    "turns": [], "extensions": {}
                }}),
            },
        );

        assert!(
            app.pending_session_recap_restore.is_none(),
            "the recap settled"
        );
        assert_eq!(
            warned(&app),
            1,
            "the warning is in the reloaded transcript exactly once"
        );
        assert!(app
            .ui
            .notice()
            .unwrap()
            .text
            .starts_with("Burin couldn't confirm whether files were restored"));
        assert!(!app
            .timeline
            .messages()
            .any(|message| message.text.starts_with("Files were not restored")));
        assert!(
            !app.handle_command_response(
                &serde_json::json!(41),
                &serde_json::json!({"available": true})
            ),
            "the old request id stays retired"
        );
    }

    /// The non-interactive fallback: no terminal to answer a modal, so the
    /// trust state arrives as a notice.
    ///
    /// Both directions are asserted from one startup each: a banner that fired
    /// unconditionally would look identical to a correct one on the untrusted
    /// case alone.
    #[test]
    fn session_startup_announces_an_untrusted_workspace_and_stays_quiet_otherwise() {
        let root = tempfile::tempdir().expect("tempdir");
        let ledger = root.path().join("workspace-trust.json");
        let _env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        std::env::set_var("BURIN_TESTING", "1");
        std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

        let root_str = root.path().to_string_lossy().into_owned();
        let startup = || SessionStartup {
            github_login_can_be_offered: false,
            session_id: "sess-trust-banner".to_string(),
            load_session_supported: true,
            image_input_supported: true,
            restore_result: None,
            replay_events: Vec::new(),
            active_prompt: false,
            parent_session_id: None,
        };

        let mut app = App::new_with_project_root(root_str.clone());
        apply_session_startup(&mut app, startup(), false);
        let notice = app.notice_text().expect("untrusted workspace banner");
        assert!(
            notice.contains(&root_str),
            "the banner names the exact path trust is keyed by: {notice}"
        );
        assert!(notice.contains("is read-only"), "{notice}");
        assert!(
            notice.contains("Run /trust"),
            "a warning that names no mechanism is why this session failed: {notice}"
        );

        burin_tui_permissions::run_trust(&root_str, &burin_tui_permissions::ActionArgs::default())
            .expect("trust the workspace");

        let mut trusted = App::new_with_project_root(root_str);
        apply_session_startup(&mut trusted, startup(), false);
        assert!(
            trusted.notice_text().is_none(),
            "a trusted workspace opens without a banner: {:?}",
            trusted.notice_text()
        );
        assert!(
            app.approval.is_none() && trusted.approval.is_none(),
            "a non-interactive startup must never mount a modal nobody can answer"
        );
    }

    /// An interactive session opens the trust question as a decision card, and
    /// asks it once. Session startup runs again on a Harn restart, and a second
    /// card would re-ask a question the user already answered.
    #[test]
    fn interactive_startup_prompts_for_trust_once_per_session() {
        let root = tempfile::tempdir().expect("tempdir");
        let ledger = root.path().join("workspace-trust.json");
        let _env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        std::env::set_var("BURIN_TESTING", "1");
        std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

        let root_str = root
            .path()
            .canonicalize()
            .expect("canonical project")
            .to_string_lossy()
            .into_owned();
        let startup = || SessionStartup {
            github_login_can_be_offered: false,
            session_id: "sess-trust-prompt".to_string(),
            load_session_supported: true,
            image_input_supported: true,
            restore_result: None,
            replay_events: Vec::new(),
            active_prompt: false,
            parent_session_id: None,
        };

        let mut app = App::new_with_project_root(root_str.clone());
        apply_session_startup(&mut app, startup(), true);

        let pending = app.approval.as_ref().expect("trust decision card");
        assert_eq!(
            pending.request.request_id,
            burin_tui_render::WORKSPACE_TRUST_REQUEST_ID
        );
        assert_eq!(pending.request.action_summary, root_str);
        assert!(
            pending.wire_id.is_null(),
            "the card is client-originated; a wire id would make teardown answer a waitpoint \
             that does not exist"
        );
        let selected = pending
            .state
            .selected_option(&pending.request)
            .expect("a default option");
        assert!(
            !selected.grants,
            "the trust card starts with read-only access: {}",
            selected.label
        );

        // A Harn restart replays startup. Simulate the user having answered by
        // clearing the card, then confirm the second startup does not re-ask.
        app.approval = None;
        apply_session_startup(&mut app, startup(), true);
        assert!(
            app.approval.is_none(),
            "a restart must not re-ask a question already put this session"
        );
        assert!(
            app.notice_text()
                .is_some_and(|n| n.contains("is read-only")),
            "the restart still reports the state as a notice: {:?}",
            app.notice_text()
        );
    }

    /// A trusted workspace is not asked, and an untrusted one that has a modal
    /// already waiting is not displaced by the card.
    #[test]
    fn the_trust_card_yields_to_a_trusted_workspace_and_to_a_waiting_approval() {
        let root = tempfile::tempdir().expect("tempdir");
        let ledger = root.path().join("workspace-trust.json");
        let _env = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_TESTING",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        std::env::set_var("BURIN_TESTING", "1");
        std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

        let root_str = root.path().to_string_lossy().into_owned();
        let startup = || SessionStartup {
            github_login_can_be_offered: false,
            session_id: "sess-trust-yield".to_string(),
            load_session_supported: true,
            image_input_supported: true,
            restore_result: None,
            replay_events: Vec::new(),
            active_prompt: false,
            parent_session_id: None,
        };

        // Control: untrusted and interactive does mount a card, so the two
        // negative cases below are measuring a suppression rather than nothing.
        let mut control = App::new_with_project_root(root_str.clone());
        apply_session_startup(&mut control, startup(), true);
        assert!(control.approval.is_some(), "control must mount the card");

        let mut occupied = App::new_with_project_root(root_str.clone());
        occupied.approval = control.approval.take();
        apply_session_startup(&mut occupied, startup(), true);
        assert_eq!(
            occupied
                .approval
                .as_ref()
                .map(|pending| pending.request.request_id.as_str()),
            Some(burin_tui_render::WORKSPACE_TRUST_REQUEST_ID),
            "the waiting approval is left in place"
        );

        burin_tui_permissions::run_trust(&root_str, &burin_tui_permissions::ActionArgs::default())
            .expect("trust the workspace");

        let mut trusted = App::new_with_project_root(root_str);
        apply_session_startup(&mut trusted, startup(), true);
        assert!(
            trusted.approval.is_none(),
            "a trusted workspace is never asked"
        );
    }

    #[test]
    fn fresh_session_startup_seeds_conversation_before_any_turn_settles() {
        let root = tempfile::tempdir().expect("tempdir");
        let root_str = root
            .path()
            .canonicalize()
            .expect("canonical project")
            .to_string_lossy()
            .into_owned();
        let mut app = App::new_with_project_root(root_str.clone());

        apply_session_startup(
            &mut app,
            SessionStartup {
                github_login_can_be_offered: false,
                session_id: "sess-no-turn".to_string(),
                load_session_supported: true,
                image_input_supported: true,
                restore_result: None,
                replay_events: Vec::new(),
                active_prompt: false,
                parent_session_id: None,
            },
            false,
        );

        let dir = conversations_dir(&root_str);
        let store_path = canonical_session_store_path(&root_str);
        assert!(
            store_path.exists(),
            "session startup creates the Harn store"
        );
        app.record_feedback("note", "anchor this before any prompt")
            .expect("feedback remains available before a settled turn");
        assert!(
            dir.join("sess-no-turn.feedback.jsonl").exists(),
            "feedback is written beside its startup snapshot"
        );

        let catalog = load_project_sessions(&root_str, 10).expect("session catalog");
        assert_eq!(catalog.entries.len(), 1);
        assert_eq!(catalog.entries[0].id, "sess-no-turn");
        assert_eq!(
            catalog.entries[0].message_count,
            Some(1),
            "the canonical feedback annotation is the first session event"
        );
    }

    #[test]
    fn fresh_session_startup_drops_previous_sessions_context_measurement() {
        let root = tempfile::tempdir().expect("tempdir");
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.session_id = Some("sess-old".to_string());
        app.runtime
            .set_context_token_breakdown(ContextTokenBreakdown {
                provider: "fixture".to_string(),
                model: "same-model".to_string(),
                call_id: "old-call".to_string(),
                iteration: 1,
                tool_format: "native".to_string(),
                segments: vec![],
                input_tokens: 45_000,
                output_budget_tokens: 5_000,
                context_tokens: 50_000,
                message_count: 1,
                native_tool_count: 0,
                provider_tool_count: 0,
            });
        assert!(app.runtime.context_token_breakdown().is_some());
        app.runtime.record_inference_speed(
            serde_json::from_value(serde_json::json!({
                "callId": "old-speed-call", "provider": "fixture", "model": "same-model",
                "phase": "complete", "isFinal": true, "elapsedMs": 6300,
                "outputTokens": 255, "outputTokensPerSecond": 51.0,
                "tokenSource": "provider"
            }))
            .expect("typed speed sample"),
        );
        assert!(app.runtime.inference_speed().is_some());

        // A failed session/load also arrives here as session/new without a
        // snapshot. Neither path may carry the old request into the new header.
        apply_session_startup(
            &mut app,
            SessionStartup {
                github_login_can_be_offered: false,
                session_id: "sess-new".to_string(),
                load_session_supported: true,
                image_input_supported: true,
                restore_result: None,
                replay_events: Vec::new(),
                active_prompt: false,
                parent_session_id: Some("sess-old".to_string()),
            },
            false,
        );

        assert_eq!(app.session_id.as_deref(), Some("sess-new"));
        assert!(app.runtime.context_token_breakdown().is_none());
        assert!(app.view().context_headroom.is_none());
        assert!(app.runtime.inference_speed().is_none());
    }

    #[test]
    fn startup_progress_message_names_in_process_startup() {
        let config = TransportStartupConfig {
            llm_mock: Default::default(),
            acp: None,
            pipeline: None,
            budget: BudgetConfig::default(),
            project_root: ".".to_string(),
        };

        assert_eq!(
            startup_progress_message(&config, &StartupSessionRequest::New),
            "Starting Burin: preparing your session..."
        );
        assert_eq!(
            startup_progress_message(
                &config,
                &StartupSessionRequest::Load {
                    session_id: "sess-1".to_string(),
                },
            ),
            "Restoring Burin session: preparing your session..."
        );
    }

    #[test]
    fn startup_progress_message_names_external_acp_startup() {
        let config = TransportStartupConfig {
            llm_mock: Default::default(),
            acp: Some(WebSocketTransportConfig {
                url: "ws://127.0.0.1:8789/acp".to_string(),
                api_key: None,
            }),
            pipeline: None,
            budget: BudgetConfig::default(),
            project_root: ".".to_string(),
        };

        assert_eq!(
            startup_progress_message(&config, &StartupSessionRequest::New),
            "Starting Burin: connecting to your agent..."
        );
    }
    /// The restart fallback, which the adopt hook alone does not cover.
    ///
    /// `apply_session_startup` runs again when the Harn supervisor restarts,
    /// after the control endpoint is already bound. A `session/load` that
    /// fails falls back to `session/new`, which lands in the no-restore branch
    /// and replaces the session id there. Entering at this function rather
    /// than at the refresh is the point: the refresh is easy to call from a
    /// test and was already being called from the other branch.
    #[tokio::test]
    async fn a_restart_that_falls_back_to_a_new_session_republishes_the_endpoint() {
        let project = tempfile::TempDir::new().expect("tempdir");
        let root = project.path().to_string_lossy().into_owned();
        let mut app = App::new_with_project_root(root);

        // The product's own chooser; a TempDir socket overruns the ceiling
        // under a long TMPDIR (#9290).
        let socket = burin_tui_host::session_control_endpoint::socket_path_for_process();
        let handle = burin_tui_headless::control_socket::bind(&socket).expect("bind");
        let mut binding = burin_tui_app::core::SessionControlBinding::new(
            project.path(),
            &socket,
            handle.clone(),
        );
        binding.adopt("sess-before-restart").expect("publish");
        app.session_id = Some("sess-before-restart".into());
        app.session_control = Some(binding);
        assert_eq!(
            handle.status().session_id.as_deref(),
            Some("sess-before-restart")
        );

        apply_session_startup(
            &mut app,
            SessionStartup {
                github_login_can_be_offered: false,
                session_id: "sess-after-fallback".to_string(),
                load_session_supported: true,
                image_input_supported: true,
                // The fallback: no snapshot to restore, so the adopt branch
                // never runs and only the direct assignment happens.
                restore_result: None,
                replay_events: Vec::new(),
                active_prompt: false,
                parent_session_id: None,
            },
            true,
        );

        assert_eq!(
            handle.status().session_id.as_deref(),
            Some("sess-after-fallback"),
            "the endpoint still answers for the session that failed to load"
        );
        assert!(
            burin_tui_host::session_control_endpoint::read(project.path(), "sess-after-fallback")
                .is_some(),
            "the new session has no address record"
        );
        assert!(
            burin_tui_host::session_control_endpoint::read(project.path(), "sess-before-restart")
                .is_none(),
            "the previous session is still advertised"
        );
        drop(handle);
        let _ = std::fs::remove_file(&socket);
    }
}
