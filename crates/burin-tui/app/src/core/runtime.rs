//! Channel-driven application loop.

mod input;
mod render_request;

use std::path::{Component, Path};
use std::sync::Arc;

use anyhow::Result;
use burin_tui_engine::{
    decode_frame, evaluate_permission_policy, AcpClientTransport, HostResponder, RenderEvent,
};
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_permissions::permission_policy::{
    Action as PolicyAction, PolicyRequest, WorkspaceBoundary,
};
use burin_tui_protocol::ToolCallLifecycle;
use burin_tui_render::{ApprovalOption, ApprovalRequest, ApprovalState};
use burin_tui_session_core::pipeline_log_needs_attention;
use burin_tui_state::AgentStatus;
use burin_tui_util::completion_control::{call_progress_visible_delta, call_progress_visible_text};
use ratatui::crossterm::event::KeyEvent;
use serde_json::{json, Map, Value};
use tokio::sync::mpsc::{self, UnboundedReceiver};
use tokio::time::{interval, Duration, MissedTickBehavior};

use burin_tui_headless::control_socket::RemoteControl;

use super::approval::WaitingApproval;
use super::metadata_preparation::{defer_host_request, DeferredHostReply};
use render_request::RenderRequest;

use super::{
    actions::{
        approval_request_from_fields_with_reader, external_action_approval_request,
        record_permission_preview_on_tool_call, record_tool_input_preview,
        run_deferred_conversation_command,
    },
    apply_render_event, App, ApprovalReplyKind, BackgroundUpdate, PendingApproval,
};

const SPINNER_FRAME_MS: u64 = 80;
const STREAM_RENDER_FRAME_MS: u64 = 33;
/// How often the loop wakes to check whether a transient notice's TTL has
/// lapsed. Only polled while a transient notice is actually mounted (the arm is
/// guarded), so it never spins in the common idle case. Coarse relative to the
/// multi-second notice TTL, so a lone confirmation still clears promptly with no
/// input while adding no meaningful wakeups otherwise.
const NOTICE_EXPIRY_TICK_MS: u64 = 250;
/// Lane policy has minute-scale cadences; a one-second guarded clock keeps the
/// idle wakeup responsive without entering the hot rendering path.
const LANE_TICK_MS: u64 = 1_000;
/// Input events from the terminal reader. Bracketed paste is kept as one
/// payload so the composer can coalesce large pastes instead of processing a
/// huge stream of synthetic keypresses.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppInput {
    Key(KeyEvent),
    Paste(String),
    /// The terminal dimensions changed. The backend already exposes the new
    /// size, so the core loop only needs to schedule a fresh frame.
    Resize,
    /// Terminal focus changed (DEC mode 1004 `FocusGained`/`FocusLost`). Carries
    /// `true` when the terminal gained focus. Drives the notification focus gate.
    Focus(bool),
    /// Mouse wheel scroll, only emitted while mouse capture is enabled. Uses
    /// the transcript scroll convention (`tui.transcript.pageOlder`/`pageNewer`):
    /// negative = toward older content, positive = toward newer.
    Scroll(i32),
    /// The terminal that owns this session hung up. Quits like Ctrl+C: the
    /// person is gone, so the turn, its workers and the session stand down.
    TerminalClosed,
}

impl From<KeyEvent> for AppInput {
    fn from(value: KeyEvent) -> Self {
        Self::Key(value)
    }
}

/// On each event it mutates the stores, answers any [`RenderEvent::HostRequest`]
/// via `responder` (so turns complete), and calls `render` whenever the visible
/// state changed.
///
/// Termination:
/// - the app sets `should_quit` (Ctrl+C), or
/// - the engine frame channel closes (engine gone), or
/// - the **key channel closes AND no turn is in flight** — the headless
///   drive-to-completion exit. The production binary's input thread never
///   closes its sender, so it only ever exits on quit; a test that queues a
///   prompt + Enter and then drops the key sender exits the moment the turn's
///   terminal event lands.
///
/// `render` is `FnMut(&App) -> Result<()>` so the same loop draws to a real
/// terminal or to a `TestBackend`. It is called once up front and after visible
/// state changes, with already-queued terminal input delivered before repaint.
///
/// `interactive` controls the human-in-the-loop approval path: when `true`, a
/// `session/request_permission` host request is intercepted into the approval
/// modal (the user's choice is replied off the [`super::Action::ModalConfirm`] path)
/// instead of being auto-answered by `responder`. Headless callers pass `false`
/// so `responder`'s policy (e.g. auto-approve) answers permission requests
/// in band, keeping the drive-to-completion semantics intact.
pub async fn run_core<R, H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    keys: UnboundedReceiver<AppInput>,
    frames: &mut UnboundedReceiver<String>,
    keymap: &KeyMap,
    responder: &H,
    render: R,
) -> Result<()>
where
    R: FnMut(&App) -> Result<()>,
    H: HostResponder + Clone + Send + Sync + 'static,
{
    // Default (headless / test) path: no UI-routed approvals.
    let mut keys = keys;
    run_core_with_mode(
        app,
        transport,
        &mut keys,
        frames,
        keymap,
        Arc::new(responder.clone()),
        false,
        render,
    )
    .await
}

/// [`run_core`] with the explicit `interactive` flag (the interactive binary
/// passes `true` to route `session/request_permission` to the approval modal).
#[allow(clippy::too_many_arguments)]
pub async fn run_core_with_mode<R, H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    keys: &mut UnboundedReceiver<AppInput>,
    frames: &mut UnboundedReceiver<String>,
    keymap: &KeyMap,
    responder: Arc<H>,
    interactive: bool,
    mut render: R,
) -> Result<()>
where
    R: FnMut(&App) -> Result<()>,
    H: HostResponder + Send + Sync + 'static,
{
    let mut resolver = ChordResolver::new(keymap);
    // Once the key channel closes we stop polling it; we keep servicing frames
    // until the in-flight turn (if any) completes, then exit.
    let mut keys_closed = false;
    let mut spinner_tick = interval(Duration::from_millis(SPINNER_FRAME_MS));
    spinner_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut stream_render_tick = interval(Duration::from_millis(STREAM_RENDER_FRAME_MS));
    stream_render_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    // Auto-expiry cadence for transient status-bar confirmations. Guarded by
    // `has_active_transient_notice`, so it only fires while one is visible.
    let mut notice_expiry_tick = interval(Duration::from_millis(NOTICE_EXPIRY_TICK_MS));
    notice_expiry_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut trust_tick = interval(burin_tui_util::workspace_trust::TRUST_POLL);
    trust_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut lane_tick = interval(Duration::from_millis(LANE_TICK_MS));
    lane_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut monitor_tick = interval(Duration::from_secs(1));
    monitor_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    // `interval` ticks immediately on first poll; consume that so the spinner
    // cadence starts after the initial frame instead of rendering twice at boot.
    spinner_tick.tick().await;
    stream_render_tick.tick().await;
    notice_expiry_tick.tick().await;
    lane_tick.tick().await;
    let mut scheduler = RenderScheduler::default();
    // Drained for the life of the loop: background work (e.g. a connected
    // service's sign-in) posts notices here so a command can run long after it
    // returned without blocking the frame loop. `App` keeps a sender clone.
    let mut background_rx = app.background_rx.take();
    let mut session_control_rx = app.session_control_rx.take();
    let (deferred_host_reply_tx, mut deferred_host_reply_rx) = mpsc::unbounded_channel();
    app.offer_project_permissions();
    app.offer_folder_consent();
    render(app)?;

    loop {
        if show_waiting_approval(app, transport, responder.as_ref())? {
            scheduler.clear();
            render(app)?;
        }
        if app.offer_project_permissions() || app.offer_folder_consent() {
            render(app)?;
        }
        // Once per iteration, so the endpoint's reported state follows the
        // session rather than the last event that happened to remember to
        // publish. Placed before the quit check so the final state is written
        // for a loop that is about to exit for a restart.
        app.sync_session_control_state();
        if app.should_quit || app.restart_harn_requested {
            break;
        }
        // Headless drive-to-completion: keys are gone and the turn finished. A
        // prompt parked on its pre-turn checkpoint counts as in flight — its
        // turn has not started yet, so exiting here would drop it silently.
        if keys_closed && !app.turn_in_flight() {
            break;
        }

        if keys_closed {
            // Keys are gone: only the frame arm remains. Selecting on a closed
            // key channel would spin (recv resolves to None instantly), so
            // poll frames plus the coalesced render cadence.
            tokio::select! {
                maybe_frame = frames.recv() => {
                    let Some(raw) = maybe_frame else {
                        // Frames channel closed: paint the final settled state
                        // (or a still-pending coalesced frame) before exit so the
                        // last screen matches state/disk.
                        let flush = scheduler.flush();
                        let settle = app.take_settle_repaint();
                        if flush || settle {
                            render(app)?;
                        }
                        break;
                    };
                    let request = dispatch_frame(
                        app,
                        transport,
                        &responder,
                        interactive,
                        &raw,
                        &deferred_host_reply_tx,
                    )?;
                    let rendered = scheduler.accept(request);
                    if rendered {
                        render(app)?;
                    }
                    // A settled turn owes one terminal paint even if the settling
                    // event did not classify as Immediate. Guarantees the settled
                    // state paints on the drive-to-completion (keys-closed) path.
                    if app.take_settle_repaint() && !rendered {
                        scheduler.clear();
                        render(app)?;
                    }
                }
                _ = stream_render_tick.tick(), if scheduler.is_pending() => {
                    if scheduler.flush() {
                        render(app)?;
                    }
                }
                maybe_reply = deferred_host_reply_rx.recv() => {
                    if let Some(reply) = maybe_reply {
                        finish_host_request(app, transport, reply)?;
                    }
                }
                _ = trust_tick.tick() => {
                    if app.check_workspace_trust(transport) {
                        scheduler.clear();
                        render(app)?;
                    }
                }
                maybe_control = recv_session_control(&mut session_control_rx) => {
                    if let Some(control) = maybe_control {
                        app.apply_session_control(transport, control)?;
                        scheduler.clear();
                        render(app)?;
                    } else {
                        session_control_rx = None;
                    }
                }
                // Also drained here, not only on the keyed path: a prompt parked
                // on its checkpoint is released by this arm, and the headless
                // drive-to-completion exit now waits for it.
                maybe_update = recv_background(&mut background_rx) => {
                    if let Some(update) = maybe_update {
                        handle_background_update(app, transport, update)?;
                        scheduler.clear();
                        render(app)?;
                    } else {
                        background_rx = None;
                    }
                }
            }
            continue;
        }

        tokio::select! {
            // Engine frames: map to state, answer host requests, and either
            // paint immediately or coalesce streaming/progress updates.
            maybe_frame = frames.recv() => {
                let Some(raw) = maybe_frame else {
                    // Frames channel closed: paint the final state before exit —
                    // a still-pending coalesced frame OR a just-settled turn both
                    // owe one terminal paint so the screen matches state/disk.
                    let flush = scheduler.flush();
                    let settle = app.take_settle_repaint();
                    if flush || settle {
                        render(app)?;
                    }
                    break;
                };
                let request = dispatch_frame(
                    app,
                    transport,
                    &responder,
                    interactive,
                    &raw,
                    &deferred_host_reply_tx,
                )?;
                let rendered = scheduler.accept(request);
                if rendered {
                    render(app)?;
                }
                // A settled turn owes one terminal paint even if the settling
                // event did not classify as an Immediate render (or a later
                // coalesced frame reset pending). Guarantees screen == state.
                if app.take_settle_repaint() && !rendered {
                    scheduler.clear();
                    render(app)?;
                }
            }
            _ = stream_render_tick.tick(), if scheduler.is_pending() => {
                if scheduler.flush() {
                    render(app)?;
                }
            }
            maybe_reply = deferred_host_reply_rx.recv() => {
                if let Some(reply) = maybe_reply {
                    finish_host_request(app, transport, reply)?;
                }
            }
            _ = spinner_tick.tick(), if (app.runtime.status() == AgentStatus::Running && !app.accessible)
                || app.background_commands.any_running() => {
                // A background command's row shows its latest output line, and
                // it can outlive the turn that started it.
                let tails_moved = app.background_commands.refresh_tails(&mut app.timeline);
                if app.runtime.status() == AgentStatus::Running && !app.accessible {
                    app.advance_spinner_frame();
                    scheduler.clear();
                    render(app)?;
                } else if tails_moved {
                    scheduler.clear();
                    render(app)?;
                }
            }
            // Auto-fade: once a transient confirmation's TTL lapses, clear it and
            // repaint so it vanishes even when the user never touches a key. The
            // arm is dormant unless a transient notice is currently mounted, so
            // the idle loop still blocks instead of spinning.
            _ = notice_expiry_tick.tick(), if app.has_active_transient_notice() => {
                if app.expire_status_notice() {
                    scheduler.clear();
                    render(app)?;
                }
            }
            _ = trust_tick.tick() => {
                if app.check_workspace_trust(transport) {
                    scheduler.clear();
                    render(app)?;
                }
            }
            _ = monitor_tick.tick(), if app.session_id.is_some() && !app.monitor_delivery.paused => {
                match super::monitor::poll(app, transport).await {
                    Ok(true) => { scheduler.clear(); render(app)?; }
                    Ok(false) => {}
                    Err(error) => {
                        super::monitor::pause(app);
                        app.set_ui_notice_sticky(Some(format!("Monitor delivery paused: {error}")));
                        scheduler.clear();
                        render(app)?;
                    }
                }
            }
            _ = lane_tick.tick(), if app.lane.is_active() && !app.turn_in_flight() && app.session_id.is_some() => {
                if super::lane::handle_tick(app, transport)? {
                    scheduler.clear();
                    render(app)?;
                }
            }
            // Background work posting notices back to the timeline.
            maybe_update = recv_background(&mut background_rx) => {
                if let Some(update) = maybe_update {
                    handle_background_update(app, transport, update)?;
                    scheduler.clear();
                    render(app)?;
                } else {
                    background_rx = None;
                }
            }
            maybe_control = recv_session_control(&mut session_control_rx) => {
                if let Some(control) = maybe_control {
                    app.apply_session_control(transport, control)?;
                    scheduler.clear();
                    render(app)?;
                } else {
                    session_control_rx = None;
                }
            }
            // Deliver queued input before paying for another frame. Under CPU
            // load a per-character redraw can strand a burst's tail for seconds.
            maybe_key = keys.recv() => {
                let Some(input) = maybe_key else { keys_closed = true; continue };
                let mut frame_repaint = false;
                let input_repaint = input::deliver_batch(app, transport, &mut resolver, input, keys, |app| {
                    // A turn can finish between keys in one input burst. Apply
                    // already-received frames before interpreting the next key.
                    // Snapshot the count so a streaming producer cannot starve input.
                    for _ in 0..frames.len() {
                        let Ok(raw) = frames.try_recv() else { break };
                        let request = dispatch_frame(
                            app, transport, &responder, interactive, &raw,
                            &deferred_host_reply_tx,
                        )?;
                        frame_repaint |= scheduler.accept(request);
                        frame_repaint |= app.take_settle_repaint();
                    }
                    frame_repaint |= show_waiting_approval(app, transport, responder.as_ref())?;
                    Ok(())
                })?;
                if input_repaint || frame_repaint {
                    scheduler.clear();
                    render(app)?;
                }
            }
        }
    }
    app.background_rx = background_rx;
    app.session_control_rx = session_control_rx;
    Ok(())
}

/// Apply a worker result on the UI thread and release work waiting for it.
pub(super) fn handle_background_update(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    update: BackgroundUpdate,
) -> Result<()> {
    match update {
        BackgroundUpdate::PromptCheckpointReady { ticket, outcome } => {
            super::actions::deliver_pending_checkpoint_submission(app, transport, ticket, outcome)?;
        }
        other => app.apply_background_update(other),
    }
    if let Err(error) = app.request_queued_session_reset(transport) {
        app.set_ui_notice_sticky(Some(error));
    }
    if let Err(error) = app.request_queued_prompt_delivery(transport) {
        app.set_ui_notice_sticky(Some(format!("Could not send the queued message: {error}")));
    }
    Ok(())
}

/// Await the next background update, or never resolve when there is no
/// receiver (so this `select!` arm stays dormant on the headless path). The
/// app holds a sender clone for the loop's lifetime, so the channel never
/// closes from under us — a `None` only means the receiver was already taken.
async fn recv_background(
    rx: &mut Option<UnboundedReceiver<BackgroundUpdate>>,
) -> Option<BackgroundUpdate> {
    match rx.as_mut() {
        Some(receiver) => receiver.recv().await,
        None => std::future::pending().await,
    }
}

/// Same shape, for the local control socket. A session with no socket bound
/// leaves the arm permanently pending, so it never wakes the loop.
async fn recv_session_control(
    rx: &mut Option<UnboundedReceiver<RemoteControl>>,
) -> Option<RemoteControl> {
    match rx.as_mut() {
        Some(receiver) => receiver.recv().await,
        None => std::future::pending().await,
    }
}

/// Route one engine frame: host *work* goes to a worker, everything else is
/// applied on the loop. Shared by the dual- and single-arm paths in
/// [`run_core_with_mode`] so both keep the same liveness guarantee.
fn dispatch_frame<H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    responder: &Arc<H>,
    interactive: bool,
    raw: &str,
    replies: &mpsc::UnboundedSender<DeferredHostReply>,
) -> Result<RenderRequest>
where
    H: HostResponder + Send + Sync + 'static,
{
    let event = decode_frame(raw);
    if defer_host_request(&event, responder, replies, interactive) {
        return Ok(RenderRequest::None);
    }
    handle_frame_render_request(app, transport, responder.as_ref(), interactive, raw)
}

/// Decode + apply one engine frame, answering host requests in band. Shared by
/// the dual- and single-arm paths in [`run_core_with_mode`].
///
/// On the interactive path a `session/request_permission` host request is
/// turned into an [`ApprovalRequest`] and parked on the app (the modal); the
/// reply is sent later when the user chooses. Every other host request — and
/// all of them on the non-interactive path — is answered immediately via
/// `responder` so the turn never blocks.
#[cfg(test)]
pub(super) fn handle_frame<R, H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    responder: &H,
    interactive: bool,
    raw: &str,
    render: &mut R,
) -> Result<()>
where
    R: FnMut(&App) -> Result<()>,
    H: HostResponder,
{
    let request = handle_frame_render_request(app, transport, responder, interactive, raw)?;
    if request != RenderRequest::None {
        return render(app);
    }
    Ok(())
}

/// Show the oldest waiting card once no other is open. Returns whether anything
/// changed: a waiting request may also be settled by the answer before it.
fn show_waiting_approval<H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    responder: &H,
) -> Result<bool>
where
    H: HostResponder,
{
    let mut changed = false;
    while !app.card_must_wait() {
        let Some(waiting) = app.waiting_approvals.pop_front() else {
            break;
        };
        changed = true;
        match waiting {
            WaitingApproval::Card(card) => app.show_or_queue_approval(*card),
            // Its turn is over or another chat is open: nobody should be asked.
            WaitingApproval::Request {
                ref session,
                prompt,
                ..
            } if *session != app.session_id
                || (prompt.is_some() && prompt != app.active_prompt_id) =>
            {
                waiting.refuse(transport)?;
            }
            WaitingApproval::Request {
                id, method, params, ..
            } => {
                let frame = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
                handle_frame_render_request(app, transport, responder, true, &frame.to_string())?;
            }
        }
    }
    app.count_waiting_approvals();
    Ok(changed)
}

/// The refusal for a consent question that arrives after the person stopped
/// the turn, in the reply shape its method expects, or `None` for a request
/// that is not a consent question.
pub(super) fn stopped_turn_consent_reply(method: &str, params: &Value) -> Option<Value> {
    if method == burin_tui_protocol::method::SESSION_REQUEST_PERMISSION {
        return Some(burin_tui_protocol::permission_cancelled_outcome());
    }
    if method != "host/call" {
        return None;
    }
    match params.get("name").and_then(Value::as_str) {
        Some("permission.request") => {
            Some(json!({"approved": false, "reason": "the turn was stopped"}))
        }
        Some("interaction.ask") => Some(json!(super::question::NO_ANSWER)),
        _ => None,
    }
}

/// Take in what a worker's host call left behind, then answer the engine.
fn finish_host_request(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    (id, response, final_reply): DeferredHostReply,
) -> Result<()> {
    app.show_changed_files();
    if final_reply.is_some() {
        app.turn_final_reply = final_reply;
    }
    transport.respond_to_host(id, response)
}

fn handle_frame_render_request<H>(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    responder: &H,
    interactive: bool,
    raw: &str,
) -> Result<RenderRequest>
where
    H: HostResponder,
{
    let event = decode_frame(raw);
    // Host requests must be answered on the request channel or the turn blocks
    // forever; do that first, before mutating state.
    if let RenderEvent::HostRequest { id, method, params } = &event {
        // A stopped turn's handler can still be finishing its step and ask for
        // consent after the stop. Asking the person to approve work they just
        // stopped is the opposite of what Esc means, so refuse it unseen.
        if interactive && app.ignore_late_turn_frames && !app.is_turn_active() {
            if let Some(reply) = stopped_turn_consent_reply(method, params) {
                transport.respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                return Ok(RenderRequest::None);
            }
        }
        if interactive && method == burin_tui_protocol::method::SESSION_REQUEST_PERMISSION {
            let fields = match burin_tui_protocol::decode_permission_request(params) {
                burin_tui_protocol::DecodedPermissionRequest::Valid(fields) => fields,
                burin_tui_protocol::DecodedPermissionRequest::Invalid(diagnostic) => {
                    let locator = diagnostic
                        .locator()
                        .map(|locator| format!(" ({locator})"))
                        .unwrap_or_default();
                    app.set_ui_notice_sticky(Some(format!(
                        "Malformed permission request{locator}; denied safely."
                    )));
                    let reply = burin_tui_protocol::permission_cancelled_outcome();
                    transport
                        .respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                    return Ok(RenderRequest::None);
                }
            };
            let request = approval_request_from_fields_with_reader(&fields, |path| {
                workspace_file_text(&app.project_root, path)
            });
            record_permission_preview_on_tool_call(app, &fields, &request);
            app.runtime.set_running_tool(&request.tool_name);
            if request.options.is_empty() {
                app.set_ui_notice_sticky(Some(
                    "Permission request contained no valid choices; denied safely.".to_string(),
                ));
                let reply = burin_tui_protocol::permission_cancelled_outcome();
                transport.respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                return Ok(RenderRequest::None);
            }
            // Safety floor: a catastrophic `run`/`process.exec` command is
            // hard-denied here too, even before the session allowlist and the
            // approval modal. A floor must hold in EVERY mode, so a prior
            // "always allow run this session" grant cannot smuggle a repo-wipe
            // through. The direct `!` path projects the same Harn decision.
            if let Some(reason) = floor_denial_for_permission(app, params, &request) {
                app.set_ui_notice_sticky(Some(format!("Blocked by safety floor: {reason}")));
                let reply = burin_tui_protocol::permission_cancelled_outcome();
                transport.respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                return Ok(RenderRequest::None);
            }
            if app.is_tool_session_denied(&request.tool_name) {
                let reply = burin_tui_render::permission_reject_option_id(&request)
                    .and_then(|id| burin_tui_render::permission_response(&request, id))
                    .unwrap_or_else(burin_tui_protocol::permission_cancelled_outcome);
                transport.respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                return Ok(RenderRequest::None);
            }
            let trust_prompt = match decide_permission(app, params, &request) {
                SessionApprovalDecision::Approve => {
                    // The same row-authorisation owner the modal path uses. A
                    // standing rule is still an authorisation, and the person
                    // reading the transcript has no other way to see one.
                    app.timeline.authorize_tool_call(
                        &fields.tool_call_id,
                        burin_tui_state::ToolAuthorization::StandingRule,
                    );
                    let reply = burin_tui_render::permission_grant_response(&request)
                        .unwrap_or_else(burin_tui_protocol::permission_cancelled_outcome);
                    transport
                        .respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                    return Ok(RenderRequest::None);
                }
                SessionApprovalDecision::Deny => {
                    let reply = burin_tui_protocol::permission_cancelled_outcome();
                    transport
                        .respond_to_host(id.clone(), burin_tui_engine::HostResponse::Ok(reply))?;
                    return Ok(RenderRequest::None);
                }
                SessionApprovalDecision::Prompt { trust } => trust,
            };
            // Otherwise route to the approval modal: park the request, flip the
            // runtime to awaiting-approval, and re-render so the modal paints.
            // The reply is sent from `confirm_modal` / `dismiss_modal` on the
            // user's choice.
            let mut request = request;
            if trust_prompt {
                request.workspace_trust_note = Some(format!(
                    "Allowing this also trusts {}, for this call and every later one, until you run /trust revoke.",
                    app.project_root
                ));
            }
            // A card that decides the folder must not be granted by a
            // reflexive Enter, the same reason the startup trust card starts
            // on "Stay read-only" (bc#8953). Start on the first option that
            // does not grant; a card with nothing but granting options is left
            // where it was rather than silently re-pointed.
            let state = if trust_prompt {
                request
                    .options
                    .iter()
                    .position(|option| !option.grants)
                    .map_or_else(ApprovalState::new, ApprovalState::with_selected)
            } else {
                ApprovalState::new()
            };
            if app.request_waits(id, method, params) {
                return Ok(RenderRequest::None);
            }
            app.open_card(PendingApproval {
                request,
                state,
                wire_id: id.clone(),
                reply_kind: ApprovalReplyKind::AcpPermission,
                program_reply: None,
                grants_workspace_trust: trust_prompt,
                tool_call_id: Some(fields.tool_call_id.clone()),
                session_command: fields
                    .raw_input
                    .as_ref()
                    .and_then(|input| input.get("command"))
                    .and_then(Value::as_str)
                    .map(|command| command.trim().to_string()),
            });
            // Harn announced this call (pending -> in_progress) before asking,
            // so the row's action clock is already running; stamp the card so
            // the user's deliberation is folded out of the shown duration.
            app.timeline.begin_tool_approval_wait(&fields.tool_call_id);
            // The turn has parked waiting for the user's approval — surface an
            // opt-in "needs input" notification. This ignores the focus gate (a
            // parked prompt blocks progress even if the user is looking here).
            app.fire_notification(
                burin_tui_util::notification_config::NotificationEvent::NeedsInput,
                0,
            );
            return Ok(RenderRequest::Immediate);
        }
        // Command-policy consent (`host/call` `permission.request`) — same
        // modal/session-allowlist/auto path as ACP `session/request_permission`,
        // but the wire reply is `{approved, reason}` for Burin's run-policy
        // consent gate. Without this park, the NeedsUi responder fail-closes
        // and the model sees a trust-killing "approval unavailable" dump.
        if interactive && method == "host/call" {
            let call_name = params.get("name").and_then(Value::as_str).unwrap_or("");
            if call_name == "interaction.ask" {
                if !app.request_waits(id, method, params) {
                    app.open_question(id.clone(), params.get("args").unwrap_or(&Value::Null));
                }
                return Ok(RenderRequest::Immediate);
            }
            if call_name == "permission.shows_card" {
                let shows = permission_shows_card(app, params.get("args").unwrap_or(&Value::Null));
                transport.respond_to_host(
                    id.clone(),
                    burin_tui_engine::HostResponse::Ok(json!(shows)),
                )?;
                return Ok(RenderRequest::None);
            }
            if call_name == "permission.request" {
                let args = params.get("args").cloned().unwrap_or(Value::Null);
                let command = args
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let tool_name = args
                    .get("tool")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("run")
                    .to_string();
                let reason = args
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or("Command requires approval");
                if command.is_empty() {
                    transport.respond_to_host(
                        id.clone(),
                        burin_tui_engine::HostResponse::Ok(json!({
                            "approved": false,
                            "reason": "empty command is not approvable",
                        })),
                    )?;
                    return Ok(RenderRequest::None);
                }
                let external_action = tool_name == "external_action";
                let request = if external_action {
                    external_action_approval_request(id, &args)
                } else {
                    ApprovalRequest::with_options(
                        format!("consent-{id}"),
                        tool_name.clone(),
                        format!("{tool_name} {command}"),
                        vec![
                            ApprovalOption::approve(
                                "allow-once",
                                burin_tui_util::localization::translate("Allow"),
                            )
                            .with_accelerator('y'),
                            ApprovalOption::approve_remember(
                                "allow-always",
                                burin_tui_util::localization::translate("Allow for this session"),
                            )
                            .with_accelerator('a'),
                            ApprovalOption::deny(
                                "reject-once",
                                burin_tui_util::localization::translate("Reject"),
                            )
                            .with_accelerator('n'),
                        ],
                    )
                };
                let synth_params = json!({
                    "toolCall": {
                        "toolCallId": format!("consent_{}", id),
                        "title": tool_name,
                        "rawInput": { "command": command },
                    }
                });
                if let Some(floor_reason) =
                    floor_denial_for_permission(app, &synth_params, &request)
                {
                    app.set_ui_notice_sticky(Some(format!(
                        "Blocked by safety floor: {floor_reason}"
                    )));
                    transport.respond_to_host(
                        id.clone(),
                        burin_tui_engine::HostResponse::Ok(json!({
                            "approved": false,
                            "reason": floor_reason,
                        })),
                    )?;
                    return Ok(RenderRequest::None);
                }
                if !external_action && app.is_tool_session_denied(&request.tool_name) {
                    transport.respond_to_host(
                        id.clone(),
                        burin_tui_engine::HostResponse::Ok(json!({
                            "approved": false,
                            "reason": format!("denied for this session: {}", request.tool_name),
                        })),
                    )?;
                    return Ok(RenderRequest::None);
                }
                // The person just allowed this exact command on its card. An
                // ordinary `run` rule or a different command approves nothing
                // here (bc#9629).
                if !external_action && app.consume_card_approval(&tool_name, &command) {
                    transport.respond_to_host(
                        id.clone(),
                        burin_tui_engine::HostResponse::Ok(json!({
                            "approved": true,
                            "reason": "approved by user on its card",
                        })),
                    )?;
                    return Ok(RenderRequest::None);
                }
                let trust_prompt = match if external_action {
                    SessionApprovalDecision::Prompt { trust: false }
                } else {
                    evaluate_session_approval(app, &synth_params, &request)
                } {
                    SessionApprovalDecision::Approve => {
                        // Same parking as the allowlist branch above: a policy
                        // the person set earlier is a standing rule, and its
                        // row is still to come.
                        app.pending_command_authorizations.insert(
                            command.clone(),
                            burin_tui_state::ToolAuthorization::StandingRule,
                        );
                        transport.respond_to_host(
                            id.clone(),
                            burin_tui_engine::HostResponse::Ok(json!({
                                "approved": true,
                                "reason": "auto-approved by /approve policy",
                            })),
                        )?;
                        return Ok(RenderRequest::None);
                    }
                    SessionApprovalDecision::Deny => {
                        transport.respond_to_host(
                            id.clone(),
                            burin_tui_engine::HostResponse::Ok(json!({
                                "approved": false,
                                "reason": reason,
                            })),
                        )?;
                        return Ok(RenderRequest::None);
                    }
                    SessionApprovalDecision::Prompt { trust } => trust,
                };
                if app.request_waits(id, method, params) {
                    return Ok(RenderRequest::None);
                }
                app.open_card(PendingApproval {
                    request,
                    state: ApprovalState::new(),
                    wire_id: id.clone(),
                    reply_kind: ApprovalReplyKind::CommandConsent,
                    program_reply: None,
                    grants_workspace_trust: trust_prompt,
                    session_command: (!external_action).then_some(command.clone()),
                    tool_call_id: None,
                });
                // The consent gate fires from inside the executing `run` tool
                // and carries no tool-call id, so attribute the wait to the one
                // row that is running. Parallel batches stay unattributed
                // rather than guessed.
                let sole_running: Option<String> = {
                    let mut running = app
                        .timeline
                        .tool_calls()
                        .filter(|entry| entry.status == burin_tui_state::ToolStatus::Running);
                    match (running.next(), running.next()) {
                        (Some(entry), None) => Some(entry.id.clone()),
                        _ => None,
                    }
                };
                if let Some(tool_call_id) = sole_running {
                    app.timeline.begin_tool_approval_wait(&tool_call_id);
                }
                app.fire_notification(
                    burin_tui_util::notification_config::NotificationEvent::NeedsInput,
                    0,
                );
                return Ok(RenderRequest::Immediate);
            }
        }
        // Answer the host request, then capture the pipeline's final-reply text
        // straight from the responder's post-dispatch `set_result` slot — the
        // SAME source the headless driver reads (`responder.take_result()`).
        // `runtime.set_result` carries the whole assistant reply harn produced and
        // is the interactive surface's ONLY source of the turn's visible text when
        // the model streamed no `AgentMessageChunk` deltas, so the `Response`
        // handler can fall back to it (burin#3762). The pump fills the slot as it
        // dispatches the `host/call`, so we read AFTER it; reading the slot (not
        // re-parsing the `host/call` wire envelope) keeps a single source of truth
        // and is immune to the envelope shape. `take_result` returns `None` for
        // every non-`set_result` host call, so the guard preserves an earlier
        // capture and a repeated `set_result` this turn keeps the latest value.
        transport.pump_host_request(responder, id.clone(), method, params)?;
        if let Some(result_text) = responder.take_result() {
            app.turn_final_reply = Some(result_text);
        }
        return Ok(RenderRequest::None);
    }
    if let RenderEvent::ToolCallUpdate {
        tool_call_id,
        tool_name: Some(tool_name),
        status,
        raw_input: Some(input),
        ..
    } = &event
    {
        // Auto-approved edits skip permission requests. Execution starts before
        // the blocking host write, while the original bytes are still on disk.
        if matches!(
            ToolCallLifecycle::from_wire(status),
            ToolCallLifecycle::Running
        ) && (!app.ignore_late_turn_frames || app.is_turn_active())
        {
            let root = app.project_root.clone();
            record_tool_input_preview(
                app,
                burin_tui_session_core::tool_call_dedup_key(tool_call_id),
                tool_name,
                input,
                |path| workspace_file_text(&root, path),
            );
        }
    }
    let finished_turn = apply_render_event(app, &event);
    let mut request = render_request_for_event(&event, finished_turn);
    if finished_turn && run_deferred_conversation_command(app, transport) {
        request = request.combine(RenderRequest::Immediate);
    }
    if !app.session_inputs_ready()
        && !app.input_sync_pending_or_failed()
        && app.sync_session_inputs(transport).is_err()
    {
        app.set_ui_notice_sticky(Some(
            "Could not share secrets and variables with this run. Use /secrets retry before continuing.".into(),
        ));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_session_reset(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    match super::actions::submit_held_prompt(app, transport) {
        Ok(true) => request = request.combine(RenderRequest::Immediate),
        Ok(false) => {}
        Err(error) => {
            app.set_ui_notice_sticky(Some(format!("Could not send your message: {error}")));
            request = request.combine(RenderRequest::Immediate);
        }
    }
    match app.request_queued_prompt_delivery(transport) {
        Ok(true) => request = request.combine(RenderRequest::Immediate),
        Ok(false) => {}
        Err(error) => {
            app.set_ui_notice_sticky(Some(format!("Could not send the queued message: {error}")));
            request = request.combine(RenderRequest::Immediate);
        }
    }
    match app.request_queued_prompt_resends(transport) {
        Ok(true) => request = request.combine(RenderRequest::Immediate),
        Ok(false) => {}
        Err(error) => {
            app.set_ui_notice_sticky(Some(format!(
                "Could not send the replacement message: {error}"
            )));
            request = request.combine(RenderRequest::Immediate);
        }
    }
    if let Err(error) = app.request_queued_mcp_catalog_refresh(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_plan_execution(transport) {
        app.set_ui_notice_sticky(Some(format!("Could not execute approved plan: {error}")));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_mcp_auth(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_canonical_fork(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_fork_to_new_session_load(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_rewind_restore(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_workspace_anchor_request(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_model_config_change(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_session_load(transport) {
        app.set_ui_notice_sticky(Some(error));
        request = request.combine(RenderRequest::Immediate);
    }
    match app.request_queued_session_recap_query(transport) {
        Ok(Some(resolution)) => {
            app.apply_session_recap_restore_resolution(resolution);
            request = request.combine(RenderRequest::Immediate);
        }
        Ok(None) => {}
        Err(error) => {
            app.set_ui_notice_sticky(Some(error));
            request = request.combine(RenderRequest::Immediate);
        }
    }
    if let Err(error) = app.request_queued_session_timeline_query(transport) {
        app.harn_timeline.record_error(error);
        app.refresh_channel_overlay();
        request = request.combine(RenderRequest::Immediate);
    }
    if let Err(error) = app.request_queued_session_timeline_subscribe(transport) {
        app.harn_timeline.record_error(error);
        request = request.combine(RenderRequest::Immediate);
    }
    Ok(request)
}

/// Catastrophic-command floor for the interactive permission path. Returns a
/// denial reason when the `run`/`process.exec` command is unambiguously
/// catastrophic. Both shell and argv requests project Harn's canonical
/// scanner, as does the direct `!` path.
fn floor_denial_for_permission(
    app: &App,
    params: &Value,
    request: &ApprovalRequest,
) -> Option<String> {
    if !matches!(
        request.tool_name.as_str(),
        "run" | "process.exec" | "process_exec" | "command_run"
    ) {
        return None;
    }
    let policy_request = policy_request_from_permission_params(&app.project_root, params, request);
    let roots = [app.project_root.as_str()];
    let decision = if let Some(command) = policy_request.args.get("command").and_then(Value::as_str)
    {
        if command.trim().is_empty() {
            return None;
        }
        burin_tui_engine::scan_shell_command(command, &roots)
    } else {
        let argv = policy_request
            .args
            .get("argv")
            .and_then(Value::as_array)?
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect::<Vec<_>>();
        if argv.is_empty() {
            return None;
        }
        burin_tui_engine::scan_argv_command(&argv, &roots)
    };
    decision.hard_denial_reason().map(str::to_string)
}

enum SessionApprovalDecision {
    Approve,
    Deny,
    /// Put the call to the user. `trust` is set when the only thing standing
    /// in its way is that the workspace is untrusted, so answering yes is a
    /// decision about the folder rather than about this one call (bc#8953).
    Prompt {
        trust: bool,
    },
}

/// True when this evaluation reached its verdict on the untrusted-workspace
/// rule, rather than on anything the user wrote.
fn matched_untrusted_workspace(
    evaluation: &burin_tui_permissions::permission_policy::Evaluation,
) -> bool {
    evaluation.rule.as_ref().is_some_and(|rule| {
        rule.id == burin_tui_permissions::permission_policy::UNTRUSTED_WORKSPACE_RULE_ID
            && rule.source.as_deref()
                == Some(burin_tui_permissions::permission_policy::UNTRUSTED_WORKSPACE_RULE_SOURCE)
    })
}

/// Who answers a tool call's permission request: what the person chose for the
/// tool in this session (burin#1460), then the rules and the remembered paths.
fn decide_permission(
    app: &App,
    params: &Value,
    request: &ApprovalRequest,
) -> SessionApprovalDecision {
    if app.is_tool_session_denied(&request.tool_name) {
        return SessionApprovalDecision::Deny;
    }
    if app.is_session_allowed(request) {
        return SessionApprovalDecision::Approve;
    }
    match evaluate_session_approval(app, params, request) {
        SessionApprovalDecision::Approve if request.person_only => {
            SessionApprovalDecision::Prompt { trust: false }
        }
        decision => decision,
    }
}

/// Whether the person would see a card about this very call. A card about
/// trusting the folder is not one.
fn permission_shows_card(app: &App, params: &Value) -> bool {
    let tool_call = &params["toolCall"];
    let paths = tool_call["locations"].as_array().into_iter().flatten();
    let paths = paths.filter_map(|location| location["path"].as_str());
    let tool_name = tool_call["title"].as_str().unwrap_or_default();
    let request = ApprovalRequest::with_options("", tool_name, "", Vec::new())
        .with_locations(paths.map(str::to_string).collect());
    matches!(
        decide_permission(app, params, &request),
        SessionApprovalDecision::Prompt { trust: false }
    )
}

fn evaluate_session_approval(
    app: &App,
    params: &Value,
    request: &ApprovalRequest,
) -> SessionApprovalDecision {
    let mut policy =
        burin_tui_permissions::build_effective_policy_without_path_approval_memory_from_paths(
            &app.project_root,
            app.approval_mode(),
            None,
            &app.policy_files,
        );
    // This surface has a person on it, so an untrusted workspace is a question
    // here, not a refusal. Without this the host projects `ask`, harn raises the
    // request, and this re-evaluation — which reads the saved document, where
    // the rule is still `deny` — would refuse the very call it was asked about
    // (bc#8953).
    policy
        .rules
        .extend(app.session_command_rules.iter().cloned());
    burin_tui_permissions::permission_policy::raise_untrusted_workspace_to_ask(&mut policy);
    let mut policy_request =
        policy_request_from_permission_params(&app.project_root, params, request);
    if request.locations.is_empty() {
        let evaluation = evaluate_permission_policy(&policy, &policy_request);
        return match evaluation.action {
            PolicyAction::Deny => SessionApprovalDecision::Deny,
            PolicyAction::Ask => SessionApprovalDecision::Prompt {
                trust: matched_untrusted_workspace(&evaluation),
            },
            PolicyAction::Allow => SessionApprovalDecision::Approve,
        };
    }

    let mut saw_prompt = false;
    let mut trust_prompt = false;
    for path in &request.locations {
        policy_request
            .args
            .insert("path".to_string(), Value::String(path.clone()));
        let evaluation = evaluate_permission_policy(&policy, &policy_request);
        match evaluation.action {
            PolicyAction::Deny => return SessionApprovalDecision::Deny,
            PolicyAction::Ask => {
                // A remembered path approval answers an ordinary `ask`, but it
                // is not a workspace-trust decision and must not stand in for
                // one: trust is keyed by folder, the memory by path.
                let trust = matched_untrusted_workspace(&evaluation);
                if trust
                    || !burin_tui_permissions::path_approval_is_remembered_from_paths(
                        &app.project_root,
                        &request.tool_name,
                        path,
                        &app.policy_files,
                    )
                {
                    saw_prompt = true;
                    trust_prompt = trust_prompt || trust;
                }
            }
            PolicyAction::Allow => {}
        }
    }
    if saw_prompt {
        SessionApprovalDecision::Prompt {
            trust: trust_prompt,
        }
    } else {
        SessionApprovalDecision::Approve
    }
}

fn policy_request_from_permission_params(
    project_root: &str,
    params: &Value,
    request: &ApprovalRequest,
) -> PolicyRequest {
    let args = params
        .get("toolCall")
        .and_then(Value::as_object)
        .and_then(|tool_call| {
            tool_call
                .get("rawInput")
                .or_else(|| tool_call.get("raw_input"))
                .or_else(|| tool_call.get("input"))
        })
        .or_else(|| params.get("rawInput"))
        .or_else(|| params.get("raw_input"))
        .or_else(|| params.get("input"))
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    PolicyRequest {
        tool_name: request.tool_name.clone(),
        args,
        policy_decision: object_field(params, &["policyDecision", "policy_decision"])
            .or_else(|| harn_policy_decision(params)),
        approval_request: params.as_object().cloned(),
        workspace_boundary: Some(WorkspaceBoundary {
            root: project_root.into(),
            declared_paths: request.locations.clone(),
        }),
    }
}

/// Harn's own location for the policy decision on a `session/request_permission`
/// frame: `toolCall._meta.harn.policyDecision`.
///
/// This is where the annotated side effect actually arrives, and it is the path
/// `burin_tui_protocol::permission` already decodes for the modal's risk
/// labels. Reading only the top-level `policyDecision` meant the evaluator saw
/// no side effect on ANY real request, so every side-effect matched rule failed
/// to match and the decision fell through — the allow-by-omission class, at the
/// seam that assembles the request rather than at the one that states the rules.
///
/// Falsifier: drop this fallback and
/// `a_fresh_session_edits_without_asking_and_still_asks_before_a_command` parks
/// a modal for a plain workspace edit.
fn harn_policy_decision(params: &Value) -> Option<Map<String, Value>> {
    params
        .get("toolCall")?
        .get("_meta")?
        .get("harn")?
        .get("policyDecision")?
        .as_object()
        .cloned()
}

fn object_field(params: &Value, names: &[&str]) -> Option<Map<String, Value>> {
    names
        .iter()
        .find_map(|name| params.get(*name).and_then(Value::as_object).cloned())
}

fn workspace_file_text(root: &str, path: &str) -> Option<String> {
    let path = Path::new(path);
    if path.is_absolute()
        || path
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
    {
        return None;
    }
    std::fs::read_to_string(Path::new(root).join(path)).ok()
}

#[derive(Default)]
struct RenderScheduler {
    pending: bool,
}

impl RenderScheduler {
    fn accept(&mut self, request: RenderRequest) -> bool {
        match request {
            RenderRequest::None => false,
            RenderRequest::Coalesced => {
                self.pending = true;
                false
            }
            RenderRequest::Immediate => {
                self.pending = false;
                true
            }
        }
    }

    fn clear(&mut self) {
        self.pending = false;
    }

    fn flush(&mut self) -> bool {
        let pending = self.pending;
        self.pending = false;
        pending
    }

    fn is_pending(&self) -> bool {
        self.pending
    }
}

fn render_request_for_event(event: &RenderEvent, finished_turn: bool) -> RenderRequest {
    if finished_turn {
        return RenderRequest::Immediate;
    }
    match event {
        RenderEvent::AgentMessageChunk { text, .. } if !text.is_empty() => RenderRequest::Coalesced,
        RenderEvent::ToolCall { .. }
        | RenderEvent::ReplayedUserMessage { .. }
        | RenderEvent::ToolCallUpdate { .. }
        | RenderEvent::Plan { .. }
        | RenderEvent::WorkerUpdate { .. }
        | RenderEvent::Notification { .. }
        | RenderEvent::SkillActivated { .. }
        | RenderEvent::SkillDeactivated { .. }
        | RenderEvent::SkillScopeTools { .. }
        | RenderEvent::StanceTransition { .. } => RenderRequest::Coalesced,
        RenderEvent::PipelineLog { level, .. } if pipeline_log_needs_attention(level) => {
            RenderRequest::Coalesced
        }
        RenderEvent::SessionUpdateOther { kind, update, .. }
            if kind == "call_progress" && has_visible_text(update) =>
        {
            RenderRequest::Coalesced
        }
        RenderEvent::Response { .. }
        | RenderEvent::Error { .. }
        | RenderEvent::TurnState { .. }
        | RenderEvent::EngineExited { .. } => RenderRequest::Immediate,
        RenderEvent::AgentMessageChunk { .. }
        | RenderEvent::AgentThoughtChunk { .. }
        | RenderEvent::PipelineLog { .. }
        | RenderEvent::SessionUpdateOther { .. }
        | RenderEvent::UserMessageAnchor { .. }
        | RenderEvent::Other(_)
        | RenderEvent::HostRequest { .. } => RenderRequest::None,
    }
}

/// Whether a `call_progress` update changes what the transcript shows. The
/// transcript applies the call's whole `visible_text` when Harn sends it and
/// the delta otherwise, so either one warrants a repaint.
fn has_visible_text(update: &serde_json::Value) -> bool {
    call_progress_visible_text(update).is_some() || call_progress_visible_delta(update).is_some()
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod turn_boundary_tests;

#[cfg(test)]
mod overwrite_preview_tests;
