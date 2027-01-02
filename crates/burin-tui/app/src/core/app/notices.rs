//! Status, transcript, and desktop-notification surfaces.
//!
//! One place decides what the user is told and how long it stays on screen.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use burin_tui_engine::AcpClientTransport;
use burin_tui_state::{MessageRole, StatusNotice};
use burin_tui_util::workspace_trust::{
    privacy_tightened_notice, trust_taken_away_notice, TakenAway, TrustWatch,
};

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::*;

impl App {
    /// The current status-bar notice text, if any — a thin accessor over the UI
    /// store used by callers that only care about the message, not its kind.
    pub fn notice_text(&self) -> Option<&str> {
        self.ui.notice().map(|notice| notice.text.as_str())
    }

    /// Arm the one-shot settle repaint. Called by `finish_turn` once a real turn
    /// has settled, so the render loop guarantees a terminal paint of the fully
    /// settled state regardless of which arm observed the turn end.
    pub fn arm_settle_repaint(&mut self) {
        self.settle_repaint_armed = true;
    }

    /// Consume the one-shot settle repaint, returning whether a settled-state
    /// paint is owed. The render loop calls this on every arm that can observe a
    /// turn end so the settled state is painted exactly once, even when no
    /// coalesced streaming frame is still pending.
    pub fn take_settle_repaint(&mut self) -> bool {
        std::mem::take(&mut self.settle_repaint_armed)
    }

    /// Push a sticky status-bar notice and persist it in transcript scrollback.
    /// Used for durable "connect this server" cards and similar standing prompts.
    /// A convenience alias for [`App::set_ui_notice_sticky`] with a guaranteed
    /// message, so the "timeline row + sticky StatusNotice" logic lives in one
    /// place.
    pub fn set_app_notice(&mut self, message: impl Into<String>) {
        self.set_ui_notice_sticky(Some(message.into()));
    }

    /// Set a transient confirmation from one event while writing one timeline
    /// row. The status-bar copy auto-clears; the scrollback copy is durable. A
    /// convenience alias for [`App::set_ui_notice`] with a guaranteed message.
    pub fn set_notice(&mut self, message: impl Into<String>) {
        self.set_ui_notice(Some(message.into()));
    }

    /// Persist a detailed transcript notice while showing a short sticky status
    /// line. Callers use this for turn errors and engine exits, which must stay
    /// visible until the next notice replaces them.
    pub fn set_notice_with_status(
        &mut self,
        transcript_message: impl Into<String>,
        status_message: impl Into<String>,
    ) {
        self.timeline.push_notice(transcript_message.into());
        self.ui
            .set_notice(Some(StatusNotice::sticky(status_message.into())));
    }

    /// Set or clear a **transient** status-bar notice — the default for slash
    /// command confirmations and other success messages. Non-empty notices also
    /// become durable timeline items; the status-bar copy flashes and auto-clears
    /// (on its TTL or the next keystroke) so confirmations never accumulate.
    /// Errors/warnings/blocking states use [`App::set_ui_notice_sticky`] instead.
    pub fn set_ui_notice(&mut self, notice: Option<String>) {
        match notice {
            Some(message) => {
                self.timeline.push_notice(message.clone());
                let seq = self.timeline.items().last().map(|item| item.seq);
                self.ui.set_notice(Some(
                    StatusNotice::transient(message).with_transcript_seq(seq),
                ));
            }
            None => self.ui.set_notice(None),
        }
    }

    /// Flash a status-bar notice and write NO transcript row.
    ///
    /// For bookkeeping the adjacent row already states. Every other notice
    /// setter here also calls `timeline.push_notice`, so "make it uncoded"
    /// only lets density hide the row at `minimal`; at every other density it
    /// still says the same thing twice. `· Approved running a command.`
    /// directly above `✓ Ran · ...` is the case this exists for (bc#8751).
    ///
    /// Use it only where a row immediately after it carries the same fact.
    /// A decision with no such row, a denial or a remembered grant, keeps its
    /// coded transcript row: nothing else would record that it happened.
    pub fn set_ui_notice_flash(&mut self, message: impl Into<String>) {
        self.ui
            .set_notice(Some(StatusNotice::transient(message.into())));
    }

    /// Persist a detailed transcript notice carrying a classification `code`
    /// while showing a short sticky status line.
    ///
    /// The coded variant of [`App::set_notice_with_status`], for the same
    /// reason [`App::set_ui_notice_coded`] exists: an uncoded row is
    /// `Informational` and vanishes at `minimal`, so a detail the reader must
    /// keep seeing needs the code to survive density.
    pub fn set_notice_with_status_coded(
        &mut self,
        transcript_message: impl Into<String>,
        status_message: impl Into<String>,
        code: &str,
    ) {
        self.timeline
            .push_coded_notice(transcript_message.into(), code);
        self.ui
            .set_notice(Some(StatusNotice::sticky(status_message.into())));
    }

    /// Set a transient status-bar notice whose durable transcript row carries a
    /// classification `code`.
    ///
    /// The code is what keeps the row visible once density starts hiding
    /// things. An uncoded notice is `Informational` and disappears at
    /// `minimal`; a decision the reader made — an approval, an accepted steer —
    /// is `Actionable` and must survive every density, because the rows after
    /// it only exist because of it.
    pub fn set_ui_notice_coded(&mut self, message: impl Into<String>, code: &str) {
        let message = message.into();
        self.timeline.push_coded_notice(message.clone(), code);
        let seq = self.timeline.items().last().map(|item| item.seq);
        self.ui.set_notice(Some(
            StatusNotice::transient(message).with_transcript_seq(seq),
        ));
    }

    /// Clear the session-open workspace-trust card as "stay read-only", if it
    /// is still mounted, and say so once.
    ///
    /// The card does not own unadvertised keys, so a user can start working with
    /// it still up. Ignoring it is the read-only answer; this makes that
    /// explicit rather than leaving a stale card for the next approval to
    /// overwrite. Records nothing, exactly as answering `Ctrl+N` records
    /// nothing.
    pub fn decline_pending_workspace_trust_card(&mut self) {
        let is_trust_card = self.approval.as_ref().is_some_and(|pending| {
            pending.request.request_id == burin_tui_render::WORKSPACE_TRUST_REQUEST_ID
        });
        if !is_trust_card {
            return;
        }
        let about_github_login = self.approval.as_ref().is_some_and(|pending| {
            pending
                .request
                .options
                .iter()
                .any(|option| option.id == burin_tui_render::GITHUB_LOGIN_ALLOW)
        });
        self.approval = None;
        if !about_github_login {
            self.announce_workspace_trust_state(true);
        }
    }

    /// Say what workspace trust now allows, in one place and once per screen.
    ///
    /// Every caller that resolves the trust question routes here, so there is
    /// one owner for the wording and one decision about where it lands. The
    /// transcript keeps the durable sentence; the status bar gets a shorter,
    /// *different* line, because the founder dogfood report on 2026-09-01 was
    /// the same sentence printed twice on one screen — once in the transcript
    /// and once in a sticky notice.
    ///
    /// Read-only is a standing condition the user needs to keep seeing, so its
    /// status line sticks and names the exact path trust is keyed by — the
    /// surprise is always which folder the session actually opened. Trust
    /// granted is a settled outcome, so its confirmation flashes and clears.
    pub fn announce_workspace_trust_state(&mut self, read_only: bool) {
        let sentence = burin_tui_permissions::trust_state_sentence(&self.project_root, read_only);
        self.timeline.push_notice(sentence);
        let status = if read_only {
            StatusNotice::sticky(burin_tui_util::localized_format!(
                "{} is read-only. Run /trust to allow changes.",
                self.project_root
            ))
        } else {
            StatusNotice::transient(
                burin_tui_util::localization::translate("Workspace trusted.").to_string(),
            )
        };
        self.ui.set_notice(Some(status));
        self.refresh_project_permissions();
    }

    /// Follow a change in the folder's trust. The engine starts with Git limits
    /// and without file checkpoints in a folder that is not trusted, so it
    /// starts again. A turn that is running when trust is given carries on and
    /// asks for itself, and the engine starts again after it; one that is
    /// running when trust is taken away stops.
    pub fn follow_workspace_trust(&mut self, was_trusted: bool) {
        // Handled here, so the watch starts over from the new answer.
        self.trust_watch = None;
        let trusted = self.project_programs_allowed();
        if was_trusted && !trusted {
            burin_tui_util::started_programs::end_all();
        }
        if trusted != was_trusted
            && burin_tui_util::paths::providers_config_needs_restart(&self.project_root)
        {
            self.timeline.push_notice(if trusted {
                "Restart Burin to use this folder's provider settings."
            } else {
                "Restart Burin to stop using this folder's provider settings."
            });
        }
        if trusted == was_trusted || !self.restart_harn_supported || self.session_id.is_none() {
            return;
        }
        self.restart_after_turn = trusted && self.is_turn_active();
        if !self.restart_after_turn {
            self.restart_harn_requested = true;
        }
    }

    /// Look whether another window or another Burin app took the folder's trust
    /// away or tightened the privacy limit, and if so stop the reply as
    /// `/trust revoke` does here. Returns whether there is something to show.
    pub fn check_workspace_trust(&mut self, transport: &dyn AcpClientTransport) -> bool {
        burin_tui_util::started_programs::follow_closely(
            self.turn_in_flight() || self.background_commands.any_running(),
        );
        let watch = match &mut self.trust_watch {
            Some(watch) if watch.project_root() == self.project_root => watch,
            slot => slot.insert(TrustWatch::new(
                &self.project_root,
                true,
                self.engine_privacy.clone(),
            )),
        };
        match watch.taken_away() {
            Some(TakenAway::Trust) => {}
            Some(TakenAway::PrivacyLimit) => {
                self.follow_saved_privacy(transport);
                return true;
            }
            None => return false,
        }
        if self.turn_in_flight() {
            // The engine also ends with the restart; its commands should not
            // have to wait for that.
            let _ = self.interrupt_in_flight(transport);
            self.reply_stopped_for = Some(TakenAway::Trust);
        } else {
            self.announce_workspace_trust_state(true);
        }
        self.follow_workspace_trust(true);
        if !self.restart_harn_requested {
            self.tell_why_reply_was_stopped();
        }
        true
    }

    /// Say why the reply ended, if something was taken away from it. Held back
    /// until the engine is back, whose own notices would replace this one.
    pub fn tell_why_reply_was_stopped(&mut self) {
        let why = match self.reply_stopped_for.take() {
            Some(TakenAway::Trust) => trust_taken_away_notice(self.project_root.as_ref()),
            Some(TakenAway::PrivacyLimit) => privacy_tightened_notice().to_string(),
            None => String::new(),
        };
        let notice = why + &std::mem::take(&mut self.discarded_notice);
        if !notice.is_empty() {
            self.set_ui_notice_sticky(Some(notice.trim_start().to_string()));
        }
    }

    /// The engine keeps the privacy limit it started with, so start it again
    /// under the saved one. That also ends the chat's helpers.
    pub(super) fn follow_saved_privacy(&mut self, transport: &dyn AcpClientTransport) {
        if self.turn_in_flight() {
            self.reply_stopped_for = Some(TakenAway::PrivacyLimit);
        }
        // Nothing that waited goes out by itself under the new limit.
        let (_, discarded) = self.hand_back_unsent();
        self.discarded_notice.push_str(&discarded);
        let _ = self.interrupt_in_flight(transport);
        if burin_tui_util::privacy_profile::load().is_err() {
            // No engine starts without a limit it can read.
            self.tell_why_reply_was_stopped();
            return;
        }
        self.pending_privacy_edit =
            Some(burin_tui_util::privacy_profile::PrivacyProfileEdit::AlreadySaved);
        self.restart_harn_requested = true;
    }

    pub fn project_programs_allowed(&self) -> bool {
        burin_tui_util::workspace_trust::allows_project_programs(self.project_root.as_ref())
    }

    /// Set a **sticky** status-bar notice — for errors, warnings, and blocking
    /// states that must persist until replaced or dismissed. Also writes a
    /// durable timeline row, mirroring [`App::set_ui_notice`].
    pub fn set_ui_notice_sticky(&mut self, notice: Option<String>) {
        match notice {
            Some(message) => {
                self.timeline.push_notice(message.clone());
                self.ui.set_notice(Some(StatusNotice::sticky(message)));
            }
            None => self.ui.set_notice(None),
        }
    }

    /// Auto-clear the status-bar notice if it is transient and its TTL has
    /// lapsed. Returns whether the notice was cleared, so the render loop can
    /// decide whether to repaint. Sticky notices are never touched.
    pub fn expire_status_notice(&mut self) -> bool {
        self.ui.clear_expired_notice(std::time::Instant::now())
    }

    /// Clear the status-bar notice if it is transient, invoked on the next user
    /// input so a confirmation vanishes the moment the user acts. Returns whether
    /// anything was cleared. Sticky errors/warnings survive.
    pub fn clear_transient_notice_on_input(&mut self) -> bool {
        self.ui.clear_transient_notice()
    }

    /// Whether a transient (auto-clearing) notice is currently visible.
    pub fn has_active_transient_notice(&self) -> bool {
        self.ui.has_active_transient_notice()
    }

    /// A short, human-facing project name derived from the workspace root, used
    /// as the notification scope.
    pub fn notification_project_name(&self) -> String {
        std::path::Path::new(&self.project_root)
            .file_name()
            .and_then(|name| name.to_str())
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .unwrap_or("workspace")
            .to_string()
    }

    /// Clear the persistent tab-title "ready" indicator, restoring the title
    /// saved when it was set. A no-op unless one is currently active. Called
    /// when the user returns — on terminal focus-gain or the next prompt submit.
    pub fn clear_ready_indicator(&mut self) {
        if self.ready_indicator_active {
            let project = self.notification_project_name();
            crate::notify::notifier().clear_ready_indicator(&project);
            self.ready_indicator_active = false;
        }
    }

    /// Fire an opt-in turn-end / needs-input notification through the configured
    /// channels. All gating (enabled, per-event flag, focus, `minTurnSeconds`)
    /// lives in the config + notifier, so callers just supply the event and the
    /// elapsed turn seconds (ignored for needs-input). A no-op when disabled.
    pub fn fire_notification(
        &mut self,
        event: burin_tui_util::notification_config::NotificationEvent,
        elapsed_secs: u64,
    ) {
        if !self.notification_config.enabled {
            return;
        }
        let focused = self.terminal_focused;
        let project = self.notification_project_name();
        // The summary thread below creates its own handle inside the closure.
        let notifier = crate::notify::notifier();
        // Persistent tab-title "ready" indicator: when a turn-end / needs-input
        // notification actually fires for an UNFOCUSED terminal on the desktop
        // channel, mark the tab (● <project> — ready / needs input) so the user
        // sees the session is done / waiting until they return. Reset on
        // focus-gain or the next prompt submit. Uses the same gate decision the
        // notifier applies below, so the indicator and the toast agree.
        let will_fire = self.notification_config.should_notify(event, focused)
            && self
                .notification_config
                .passes_min_turn(event, elapsed_secs);
        if will_fire
            && !focused
            && self.notification_config.channels.desktop
            && notifier.set_ready_indicator(event, &project)
        {
            self.ready_indicator_active = true;
        }
        // The session's name, or "" when it has none yet. Every call below used
        // to pass "" unconditionally, so `notification-summary.harn` was asked
        // to name a session it had never been told the name of and simply
        // omitted its `Session:` line (bc#6560). Empty still means "unnamed",
        // which keeps `describe_scope`'s project-name fallback working.
        let session_title = self.notification_session_title();
        // Plain path (default): unchanged from PR1 — no LLM, no latency.
        if !self.notification_config.summary.enabled {
            notifier.maybe_notify(
                &self.notification_config,
                event,
                focused,
                elapsed_secs,
                &project,
                &session_title,
            );
            return;
        }
        // Summary path: gate once here (so a suppressed notification never spawns
        // the subprocess), then resolve the headline OFF the render loop and
        // deliver. A summary failure degrades to the plain message — it must
        // never suppress the notification.
        if !self.notification_config.should_notify(event, focused)
            || !self
                .notification_config
                .passes_min_turn(event, elapsed_secs)
        {
            return;
        }
        let config = self.notification_config.clone();
        let project_root = self.project_root.clone();
        let detail = self.last_assistant_notification_context(event);
        let summary_project = project.clone();
        let summary_title = session_title.clone();
        let model_children = self.model_children.clone();
        let session_route = self.turn_route.clone();
        let spawn = std::thread::Builder::new()
            .name("burin-notify-summary".to_string())
            .spawn(move || {
                let (message, urgency) = crate::notify::resolve_summary_message(
                    &project_root,
                    event,
                    &summary_project,
                    &summary_title,
                    detail.as_deref(),
                    &config.summary.model,
                    session_route
                        .as_ref()
                        .map(|(provider, model)| (provider.as_str(), model.as_str())),
                    model_children.as_ref().map(|children| {
                        children as &dyn burin_tui_util::harn_driver::ModelPipelineRunner
                    }),
                );
                crate::notify::notifier().deliver_message(
                    &message,
                    &config.channels,
                    event,
                    urgency,
                );
            });
        // If the OS refuses the thread, degrade to the plain synchronous path
        // rather than dropping the notification entirely.
        if spawn.is_err() {
            notifier.maybe_notify(
                &self.notification_config,
                event,
                focused,
                elapsed_secs,
                &project,
                &session_title,
            );
        }
    }

    /// This session's name for notification copy, or `""` when it has none yet.
    ///
    /// Empty is the honest answer for an unnamed session: it lets
    /// `describe_scope` fall back to the project name instead of announcing
    /// "New conversation" as though that were a name.
    fn notification_session_title(&self) -> String {
        self.session_id
            .as_deref()
            .and_then(|id| {
                burin_tui_util::conversation_store::read_session_title(&self.project_root, id)
            })
            .unwrap_or_default()
    }

    /// Best-effort last assistant message text used as summary context for a
    /// completed/failed turn. Returns `None` for needs-input (a parked approval
    /// has no assistant prose here) and caps the length so the summary prompt
    /// stays small.
    fn last_assistant_notification_context(
        &self,
        event: burin_tui_util::notification_config::NotificationEvent,
    ) -> Option<String> {
        use burin_tui_util::notification_config::NotificationEvent;
        if matches!(event, NotificationEvent::NeedsInput) {
            return None;
        }
        let text = self
            .timeline
            .messages()
            .filter(|message| matches!(message.role, MessageRole::Assistant))
            .last()
            .map(|message| message.text.trim())
            .filter(|text| !text.is_empty())?;
        Some(text.chars().take(600).collect())
    }

    /// Set or clear a transient status line without adding a transcript row.
    pub fn set_status_notice(&mut self, notice: Option<String>) {
        self.ui.set_notice(notice.map(StatusNotice::transient));
    }

    /// Clear status-bar notices without adding scrollback.
    pub fn clear_notices(&mut self) {
        self.ui.set_notice(None);
    }
}
