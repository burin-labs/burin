//! Configured turn-end and needs-input notifications shared by product surfaces.
//!
//! A [`Notifier`] delivers a small message through the channels the user opted
//! into (see [`crate::notification_config`]). There are two backends:
//!
//! - **Terminal**: raw escape sequences written to the tty. This is the only
//!   path that survives an SSH session, since the notification is forwarded by
//!   the user's local terminal emulator (iTerm2/WezTerm/kitty translate OSC 9 /
//!   OSC 777 into a real desktop toast). The escape-sequence CONSTRUCTION is a
//!   set of PURE functions returning `String`, so they are unit-tested without a
//!   real tty. Title/body are sanitized so a `;` or control char can't break out
//!   of the OSC frame.
//! - **Native**: a real OS toast + sound hint via `notify-rust`. It is richer
//!   (title, sound) but only reaches the local desktop, so it is used when the
//!   session is local. Sends run off the render loop. One-shot coordinators
//!   wait briefly for queued attempts after runtime cleanup, then report any
//!   unfinished attempts. Missing daemons remain best-effort.
//!
//! Channel selection (driven by config):
//! - `channels.desktop`: route through the terminal OSC path when it is the
//!   reliable surface — over SSH (the only thing that reaches the user's
//!   machine), on macOS (a non-bundled CLI cannot post a `notify-rust` toast),
//!   or when the local emulator is a known OSC-9/777 renderer (iTerm2, WezTerm,
//!   Ghostty, Kitty, VS Code). Otherwise (Linux/Windows local) prefer the native
//!   toast (carries a title, sound hint, and urgency). See
//!   [`prefer_terminal_notification`].
//! - `channels.bell`: the terminal bell (a single `\x07` BEL). We only emit the
//!   byte — the TERMINAL owns what it means: an audible beep, a visual flash, or
//!   nothing, per the user's emulator settings. Nothing to make "pleasant" here;
//!   it is the user's terminal preference by design. Independent of desktop.
//! - `channels.sound`: the audible cue we DO control. On the native path it is a
//!   `notify-rust` sound hint (the desktop environment picks the tone). On the
//!   terminal path (which carries no sound hint) we play a pleasant, event-
//!   appropriate system sound ourselves ([`play_system_sound`]): a bright chime
//!   on turn-complete, a gentle nudge on needs-input, a subdued tone on failure.
//!   Independent of bell.

use std::io::{IsTerminal, Write};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::notification_config::{NotificationChannels, NotificationConfig, NotificationEvent};

/// Where terminal delivery may write. Coordinators reserve stdout for their
/// structured result and use an attached stderr terminal instead.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum NotificationSurface {
    #[default]
    Interactive,
    Coordinator,
}

#[derive(Clone, Default)]
struct DeliveryContext {
    surface: NotificationSurface,
    test_build: bool,
    tasks: Option<Arc<Mutex<DeliveryTasks>>>,
}

const DELIVERY_SHUTDOWN_BUDGET: Duration = Duration::from_secs(2);

#[derive(Default)]
struct DeliveryTasks {
    closed: bool,
    pending: Vec<Receiver<()>>,
    failed: usize,
    receipt: Option<NotificationDeliveryReport>,
}

/// Completion of native delivery attempts, not an acknowledgement from a desktop.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NotificationDeliveryReport {
    pub attempted: usize,
    pub completed: usize,
    pub pending: usize,
    pub unavailable: usize,
}

impl DeliveryContext {
    fn dispatch(
        &self,
        name: &str,
        delivery: impl FnOnce() + Send + 'static,
    ) -> Option<std::thread::JoinHandle<()>> {
        let Some(tasks) = &self.tasks else {
            return std::thread::Builder::new()
                .name(name.to_string())
                .spawn(delivery)
                .ok();
        };
        let mut tasks = tasks.lock().expect("notification tasks lock");
        if tasks.closed {
            return None;
        }
        let (completed, completion) = mpsc::channel();
        match std::thread::Builder::new()
            .name(name.to_string())
            .spawn(move || {
                delivery();
                let _ = completed.send(());
            }) {
            Ok(task) => {
                tasks.pending.push(completion);
                Some(task)
            }
            Err(_) => {
                tasks.failed += 1;
                None
            }
        }
    }

    fn finish(&self, budget: Duration) -> NotificationDeliveryReport {
        let Some(tasks) = &self.tasks else {
            return NotificationDeliveryReport::default();
        };
        let (pending, failed) = {
            let mut tasks = tasks.lock().expect("notification tasks lock");
            if let Some(receipt) = tasks.receipt {
                return receipt;
            }
            tasks.closed = true;
            let pending = std::mem::take(&mut tasks.pending);
            let failed = std::mem::take(&mut tasks.failed);
            tasks.receipt = Some(NotificationDeliveryReport {
                attempted: pending.len() + failed,
                pending: pending.len(),
                unavailable: failed,
                ..Default::default()
            });
            (pending, failed)
        };
        let mut report = NotificationDeliveryReport {
            attempted: pending.len() + failed,
            unavailable: failed,
            ..Default::default()
        };
        let deadline = Instant::now() + budget;
        for completion in pending {
            match completion.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(()) => report.completed += 1,
                Err(RecvTimeoutError::Timeout) => report.pending += 1,
                Err(RecvTimeoutError::Disconnected) => report.unavailable += 1,
            }
        }
        tasks.lock().expect("notification tasks lock").receipt = Some(report);
        report
    }

    fn muted(&self) -> bool {
        cfg!(test)
            || self.test_build
            || std::env::var_os("BURIN_NOTIFY_SILENT").is_some()
            || (self.surface == NotificationSurface::Interactive
                && !std::io::stdout().is_terminal())
    }

    fn terminal_available(&self) -> bool {
        match self.surface {
            NotificationSurface::Interactive => std::io::stdout().is_terminal(),
            NotificationSurface::Coordinator => std::io::stderr().is_terminal(),
        }
    }
}

#[cfg(test)]
fn notifications_muted() -> bool {
    DeliveryContext::default().muted()
}

/// BEL terminator for OSC strings.
const BEL: char = '\u{07}';
/// ESC introducer for OSC strings.
const ESC: char = '\u{1b}';

/// How salient a delivered notification should be. `Attention` raises the OS
/// toast urgency hint (where supported); `Normal` is the default. Needs-input is
/// inherently `Attention`; a completed/failed turn is `Normal` unless the
/// summary pipeline flags it. The hint stays inside the user's already-enabled
/// desktop channel — it never adds a channel the user opted out of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationUrgency {
    Normal,
    Attention,
}

impl NotificationUrgency {
    /// Baseline urgency for an event before any summary result: needs-input is
    /// attention (the user must act), everything else is normal.
    pub fn for_event(event: NotificationEvent) -> Self {
        match event {
            NotificationEvent::NeedsInput => Self::Attention,
            NotificationEvent::TurnComplete | NotificationEvent::Failed => Self::Normal,
        }
    }

    /// Map the summary pipeline's coarse `urgency` string (`normal | attention`)
    /// onto the enum, defaulting to `Normal`.
    pub fn from_summary(raw: &str) -> Self {
        if raw.trim().eq_ignore_ascii_case("attention") {
            Self::Attention
        } else {
            Self::Normal
        }
    }

    /// The more prominent of two urgencies (`Attention` wins), so a summary
    /// result can raise a baseline but never quiet it.
    pub fn escalated(self, other: Self) -> Self {
        if self == Self::Attention || other == Self::Attention {
            Self::Attention
        } else {
            Self::Normal
        }
    }

    fn is_attention(self) -> bool {
        matches!(self, Self::Attention)
    }
}

/// The delivery payload: a short title plus a one-line body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotificationMessage {
    pub title: String,
    pub body: String,
}

impl NotificationMessage {
    /// Build a message from the fired event plus the session's identity.
    ///
    /// `project` is the project directory name and `session_title` is a short
    /// derived task title (may be empty).
    pub fn for_event(event: NotificationEvent, project: &str, session_title: &str) -> Self {
        let scope = describe_scope(project, session_title);
        let body = match event {
            NotificationEvent::TurnComplete => format!("{scope}: ready"),
            NotificationEvent::Failed => format!("{scope}: turn failed"),
            NotificationEvent::NeedsInput => format!("{scope}: waiting for your input"),
        };
        Self {
            title: "Burin Code".to_string(),
            body,
        }
    }

    /// Build the message for a lane that stopped because it declared itself
    /// blocked on something it cannot resolve.
    ///
    /// This is primary UI, so it carries no internal vocabulary: the reader
    /// gets what happened, what it is blocked on, and the fact that the lane
    /// is now waiting on them. `topic` is the lane's own description of the
    /// block and may be empty.
    pub fn for_lane_blocked(project: &str, topic: &str) -> Self {
        let topic_label = if topic.trim().is_empty() {
            "something upstream"
        } else {
            topic.trim()
        };
        Self {
            title: "Burin Code".to_string(),
            body: format!(
                "{project}: lane stopped, blocked on {topic_label}. \
                 It needs you before it can continue."
            ),
        }
    }
}

/// Compose the "<project> · <title>" scope prefix, tolerating empty inputs.
fn describe_scope(project: &str, session_title: &str) -> String {
    match (project.trim(), session_title.trim()) {
        ("", "") => "Burin session".to_string(),
        (project, "") => project.to_string(),
        ("", title) => title.to_string(),
        (project, title) => format!("{project}, {title}"),
    }
}

/// Replace control characters and the OSC field delimiter `;` so a title/body
/// can never break out of the escape frame. Returns a single-line string.
pub fn sanitize_field(input: &str) -> String {
    input
        .chars()
        .map(|ch| {
            if ch == ';' {
                ','
            } else if ch.is_control() {
                ' '
            } else {
                ch
            }
        })
        .collect()
}

/// The terminal bell (`\x07`).
pub fn bell_sequence() -> String {
    BEL.to_string()
}

/// OSC 9: `\x1b]9;<body>\x07`. A widely-supported "growl"-style toast body.
pub fn osc9_sequence(body: &str) -> String {
    format!("{ESC}]9;{}{BEL}", sanitize_field(body))
}

/// OSC 777: `\x1b]777;notify;<title>;<body>\x07` (rxvt/kitty/WezTerm).
pub fn osc777_sequence(title: &str, body: &str) -> String {
    format!(
        "{ESC}]777;notify;{};{}{BEL}",
        sanitize_field(title),
        sanitize_field(body)
    )
}

/// OSC 0: `\x1b]0;<title>\x07`. Sets the terminal window/tab title.
pub fn osc0_title_sequence(title: &str) -> String {
    format!("{ESC}]0;{}{BEL}", sanitize_field(title))
}

/// The plain tab title used after clearing the "ready" indicator.
pub fn base_title(project: &str) -> String {
    describe_scope(project, "")
}

/// The persistent tab-title "ready" indicator for a fired turn-end /
/// needs-input notification, or `None` for events that don't get one (a failed
/// turn surfaces only as a toast, not a lingering title). A leading `●` marks
/// the session so its tab stands out until the user returns to it.
pub fn ready_indicator_title(event: NotificationEvent, project: &str) -> Option<String> {
    let scope = describe_scope(project, "");
    match event {
        NotificationEvent::TurnComplete => Some(format!("\u{25cf} {scope} — ready")),
        NotificationEvent::NeedsInput => Some(format!("\u{25cf} {scope} — needs input")),
        NotificationEvent::Failed => None,
    }
}

/// Whether we appear to be inside an SSH session, in which case a native toast
/// would only reach the remote host — so the terminal-forwarded OSC path wins.
fn is_ssh_session() -> bool {
    ["SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT"]
        .iter()
        .any(|key| std::env::var_os(key).is_some_and(|value| !value.is_empty()))
}

/// Case-insensitive check that env var `key` equals `expected`.
fn env_eq_ignore_case(key: &str, expected: &str) -> bool {
    std::env::var(key).is_ok_and(|value| value.trim().eq_ignore_ascii_case(expected))
}

/// Non-empty env var presence check.
fn env_is_set(key: &str) -> bool {
    std::env::var_os(key).is_some_and(|value| !value.is_empty())
}

/// Best-effort detection of a terminal emulator that renders OSC 9 / OSC 777
/// desktop toasts for a LOCAL session (not just over SSH). iTerm2, WezTerm,
/// Ghostty, Kitty, and the VS Code integrated terminal all translate the
/// escape-sequence notifications into a real banner. This is a heuristic over
/// environment variables the emulators export — any match wins.
fn terminal_supports_osc() -> bool {
    // Well-known `TERM_PROGRAM` identifiers.
    for program in ["iTerm.app", "WezTerm", "ghostty", "vscode"] {
        if env_eq_ignore_case("TERM_PROGRAM", program) {
            return true;
        }
    }
    // Kitty advertises itself through `TERM` (e.g. `xterm-kitty`).
    if std::env::var("TERM")
        .map(|term| term.to_ascii_lowercase().contains("kitty"))
        .unwrap_or(false)
    {
        return true;
    }
    // Emulator-specific marker variables (presence is enough).
    [
        "KITTY_WINDOW_ID",
        "GHOSTTY_RESOURCES_DIR",
        "GHOSTTY_BIN_DIR",
        "WEZTERM_PANE",
    ]
    .iter()
    .any(|key| env_is_set(key))
}

/// Whether to route a desktop notification through the terminal OSC path rather
/// than the native `notify-rust` toast.
///
/// The terminal path wins when:
/// - we are over SSH (a native toast would land on the remote host), OR
/// - we are on macOS (a bare, non-bundled CLI binary cannot post a
///   `notify-rust`/`mac-notification-sys` toast — `.show()` silently fails), OR
/// - the local terminal emulator is known to render OSC 9 / OSC 777 toasts.
///
/// Otherwise (Linux/Windows local, without a known OSC terminal) the native
/// backend integrates properly with the desktop environment and is preferred.
fn prefer_terminal_notification() -> bool {
    is_ssh_session() || cfg!(target_os = "macos") || terminal_supports_osc()
}

/// The macOS system sound file for `event` — the ONE place the tone-per-event
/// choice lives. These are stock `/System/Library/Sounds` files, so a user's
/// system alert-sound customizations do not apply; we pick a pleasant, event-
/// appropriate tone deliberately:
/// - turn-complete → `Glass` (a bright, satisfying "done" chime — the pleasant
///   default that motivated the issue),
/// - needs-input → `Ping` (a gentle nudge that the agent is waiting),
/// - failed → `Basso` (macOS's conventional subdued error tone).
///
/// A missing file makes `afplay` no-op, so an OS that renamed a sound simply
/// stays silent rather than erroring.
///
/// Only the macOS terminal-OSC path plays these files itself; on other targets
/// the desktop backend owns the tone, so the mapping is compiled only where it
/// is consumed (macOS) or asserted (tests).
#[cfg(any(target_os = "macos", test))]
fn system_sound_file(event: NotificationEvent) -> &'static str {
    match event {
        NotificationEvent::TurnComplete => "/System/Library/Sounds/Glass.aiff",
        NotificationEvent::NeedsInput => "/System/Library/Sounds/Ping.aiff",
        NotificationEvent::Failed => "/System/Library/Sounds/Basso.aiff",
    }
}

/// Play the terminal path's system sound off the render loop. Delivery is
/// best-effort and the worker reaps its child process.
fn play_system_sound(event: NotificationEvent, context: &DeliveryContext) {
    // The same surface and explicit-silence gates apply to every delivery leaf.
    if !context.muted() {
        #[cfg(target_os = "macos")]
        {
            let sound = system_sound_file(event);
            let _ = context.dispatch("burin-notify-sound", move || {
                let mut command = std::process::Command::new("/usr/bin/afplay");
                command.arg(sound).env_clear();
                let _ = crate::harn_driver::run_harn_child(
                    &mut command,
                    Some(DELIVERY_SHUTDOWN_BUDGET),
                );
            });
        }
        #[cfg(not(target_os = "macos"))]
        let _ = (event, context);
    }
    // Other platforms: the native backend carries the sound hint on its own
    // path, and Linux OSC terminals typically ring their own bell — no-op here.
}

/// Terminal delivery uses the surface's descriptor; sequence construction stays pure.
#[derive(Clone, Default)]
struct TerminalBackend {
    context: DeliveryContext,
}

impl TerminalBackend {
    fn write_raw(&self, sequence: &str) {
        // Ready indicators also reach this leaf without passing through deliver.
        if self.context.muted() || !self.context.terminal_available() {
            return;
        }
        // Best-effort: a failed write to stdout must never break the frame loop.
        let mut output: Box<dyn Write> = match self.context.surface {
            NotificationSurface::Interactive => Box::new(std::io::stdout()),
            NotificationSurface::Coordinator => Box::new(std::io::stderr()),
        };
        let _ = output.write_all(sequence.as_bytes());
        let _ = output.flush();
    }

    fn ring_bell(&self) {
        self.write_raw(&bell_sequence());
    }

    fn emit_desktop(&self, message: &NotificationMessage) {
        // OSC 777 carries a title; OSC 9 is the broadest-supported fallback body.
        self.write_raw(&osc777_sequence(&message.title, &message.body));
        self.write_raw(&osc9_sequence(&message.body));
    }
}

/// Native OS toast backend via `notify-rust`. The send is spawned off the render
/// loop and errors are swallowed.
#[derive(Clone, Default)]
struct NativeBackend {
    context: DeliveryContext,
}

impl NativeBackend {
    fn toast(&self, message: &NotificationMessage, with_sound: bool, urgency: NotificationUrgency) {
        if self.context.muted() {
            return;
        }
        let summary = message.title.clone();
        let body = message.body.clone();
        // Underscore-prefixed: the `urgency` builder only exists on the
        // XDG/Windows backends (the default macOS backend has no equivalent
        // without the preview feature), so the read below is cfg-gated and this
        // binding is unused on macOS — the prefix keeps it warning-free there.
        let _prominent = urgency.is_attention();
        let _ = self.context.dispatch("burin-notify", move || {
            let mut notification = notify_rust::Notification::new();
            notification.summary(&summary).body(&body);
            if with_sound {
                // Default OS sound hint; harmless where unsupported.
                notification.sound_name("default");
            }
            // Raise the toast urgency hint for attention notifications where
            // the platform supports it (stays within the already-enabled
            // desktop channel — never adds an opted-out channel).
            #[cfg(any(all(unix, not(target_os = "macos")), target_os = "windows"))]
            if _prominent {
                notification.urgency(notify_rust::Urgency::Critical);
            }
            let _ = notification.show();
        });
    }
}

/// Delivers notifications through the opted-in channels.
#[derive(Clone, Default)]
pub struct Notifier {
    terminal: TerminalBackend,
    native: NativeBackend,
}

impl Notifier {
    pub fn new() -> Self {
        Self::default()
    }

    /// Preserve the caller's test-build suppression when this module is linked
    /// as a dependency of a product crate's unit tests.
    pub fn for_surface(surface: NotificationSurface, test_build: bool) -> Self {
        let context = DeliveryContext {
            surface,
            test_build,
            tasks: (surface == NotificationSurface::Coordinator)
                .then(|| Arc::new(Mutex::new(DeliveryTasks::default()))),
        };
        Self {
            terminal: TerminalBackend {
                context: context.clone(),
            },
            native: NativeBackend { context },
        }
    }

    /// Close delivery admission and wait at most two seconds for queued attempts.
    /// Interactive delivery stays detached from the render loop.
    pub fn finish_delivery(&self) -> NotificationDeliveryReport {
        self.native.context.finish(DELIVERY_SHUTDOWN_BUDGET)
    }

    /// Fire a notification for `event` if the config gates allow it (enabled,
    /// per-event flag, focus gate, and the `minTurnSeconds` floor).
    pub fn maybe_notify(
        &self,
        config: &NotificationConfig,
        event: NotificationEvent,
        focused: bool,
        elapsed_secs: u64,
        project: &str,
        session_title: &str,
    ) {
        let message = NotificationMessage::for_event(event, project, session_title);
        self.maybe_notify_message(config, event, focused, elapsed_secs, &message);
    }

    /// Deliver a product-specific message through the same event and channel gates.
    pub fn maybe_notify_message(
        &self,
        config: &NotificationConfig,
        event: NotificationEvent,
        focused: bool,
        elapsed_secs: u64,
        message: &NotificationMessage,
    ) {
        if !config.should_notify(event, focused) || !config.passes_min_turn(event, elapsed_secs) {
            return;
        }
        self.deliver(
            message,
            &config.channels,
            event,
            NotificationUrgency::for_event(event),
        );
    }

    /// Force a sample notification through the configured channels, ignoring the
    /// enabled/focus/min-turn gates. Backs `/notify test` so a user can verify
    /// their terminal / OS setup.
    pub fn fire_test(&self, config: &NotificationConfig, project: &str, session_title: &str) {
        let event = NotificationEvent::TurnComplete;
        let message = NotificationMessage::for_event(event, project, session_title);
        // For a test, always exercise every channel the user has enabled so the
        // setup is fully verified.
        self.deliver(
            &message,
            &config.channels,
            event,
            NotificationUrgency::Normal,
        );
    }

    /// Announce a lane spend-cap stop. Starting lane mode is an explicit opt-in,
    /// so this lifecycle notification does not depend on the separate global
    /// notification enable bit; it still honors the user's selected channels.
    pub fn fire_lane_offboard(&self, config: &NotificationConfig, project: &str, spent_usd: f64) {
        let message = NotificationMessage {
            title: "Burin Code".to_string(),
            body: format!("{project}: lane stopped at ${spent_usd:.2} spend cap"),
        };
        self.deliver(
            &message,
            &config.channels,
            NotificationEvent::Failed,
            NotificationUrgency::Attention,
        );
    }

    /// Announce a lane ripcord stop (`blocked_upstream`). Same opt-in lifecycle
    /// path as spend-cap offboard: the user armed `/lane`, so the stop is
    /// surfaced even when ordinary turn notifications are quiet.
    ///
    /// The wording lives in [`NotificationMessage::for_lane_blocked`] so it is
    /// provable without posting a real notification.
    pub fn fire_lane_ripcord(&self, config: &NotificationConfig, project: &str, topic: &str) {
        let message = NotificationMessage::for_lane_blocked(project, topic);
        self.deliver(
            &message,
            &config.channels,
            NotificationEvent::Failed,
            NotificationUrgency::Attention,
        );
    }

    /// Deliver an already-built message through the opted-in channels, without
    /// re-running the enabled/focus/min-turn gates. Used by the summary path,
    /// which gates once up-front and then resolves the headline + urgency
    /// off-loop.
    pub fn deliver_message(
        &self,
        message: &NotificationMessage,
        channels: &NotificationChannels,
        event: NotificationEvent,
        urgency: NotificationUrgency,
    ) {
        self.deliver(message, channels, event, urgency);
    }

    /// Set a persistent tab-title "ready" indicator for a fired turn-end /
    /// needs-input notification. Returns whether a title was written (`false`
    /// for events without an indicator, e.g. a failed turn) so the caller only
    /// arms its reset when there is something to clear. Callers own every gate
    /// (enabled, `channels.desktop`, unfocused) — this only writes.
    pub fn set_ready_indicator(&self, event: NotificationEvent, project: &str) -> bool {
        let Some(title) = ready_indicator_title(event, project) else {
            return false;
        };
        self.terminal.write_raw(&osc0_title_sequence(&title));
        true
    }

    /// Clear the "ready" indicator by re-emitting the plain title via OSC 0.
    /// Some emulators render OSC 0 titles but ignore the XTerm title stack, so a
    /// deterministic title write is the only reliable clear path.
    pub fn clear_ready_indicator(&self, project: &str) {
        self.terminal
            .write_raw(&osc0_title_sequence(&base_title(project)));
    }

    fn deliver(
        &self,
        message: &NotificationMessage,
        channels: &NotificationChannels,
        event: NotificationEvent,
        urgency: NotificationUrgency,
    ) {
        if channels.bell {
            self.terminal.ring_bell();
        }
        if channels.desktop {
            if prefer_terminal_notification() {
                // The terminal-forwarded OSC path is the reliable surface here:
                // over SSH the native toast lands on the server, and on macOS a
                // non-bundled CLI cannot post a `notify-rust` toast at all. The
                // OSC frame has no sound hint, so ring an event-appropriate,
                // pleasant system sound ourselves when the user opted into
                // `sound`.
                self.terminal.emit_desktop(message);
                if channels.sound {
                    play_system_sound(event, &self.terminal.context);
                }
            } else {
                // Linux/Windows local: the native toast is richer (title + sound
                // + urgency hint) and integrates with the desktop environment.
                self.native.toast(message, channels.sound, urgency);
            }
        }
    }
}

/// Map a [`NotificationEvent`] to the summary pipeline's `event` contract string.
///
/// These strings are a cross-host contract: they MUST stay in lockstep with the
/// Swift `NotificationSummaryService.eventKey` and the `event` values consumed by
/// `oneshot/notification-summary.harn`. A change on any one surface without the
/// others silently breaks summary routing; each surface pins the literals in its
/// own unit test.
fn summary_event_key(event: NotificationEvent) -> &'static str {
    match event {
        NotificationEvent::TurnComplete => "turn_complete",
        NotificationEvent::Failed => "failed",
        NotificationEvent::NeedsInput => "needs_input",
    }
}

/// Resolve the notification message for `event`, replacing the plain body with a
/// one-line LLM headline when `notifications.summary` is enabled and a model
/// resolves.
///
/// ANY failure — a missing/failed Harn binary, an unreachable model, an
/// `ok:false` envelope, or an empty headline — degrades to the plain PR1
/// message. The headline is sanitized like any other field so an LLM string can
/// never break out of the OSC frame. This runs the `harn` subprocess, so callers
/// must invoke it OFF the render loop.
#[allow(clippy::too_many_arguments)]
pub fn resolve_summary_message(
    project_root: &str,
    event: NotificationEvent,
    project: &str,
    session_title: &str,
    detail: Option<&str>,
    model: &str,
    session_route: Option<(&str, &str)>,
    runner: Option<&dyn crate::harn_driver::ModelPipelineRunner>,
) -> (NotificationMessage, NotificationUrgency) {
    let plain = NotificationMessage::for_event(event, project, session_title);
    let baseline = NotificationUrgency::for_event(event);
    let Some(runner) = runner else {
        return (plain, baseline);
    };
    match summary_headline(
        project_root,
        event,
        project,
        session_title,
        detail,
        model,
        session_route,
        runner,
    ) {
        Some((headline, urgency)) if !headline.trim().is_empty() => (
            NotificationMessage {
                title: plain.title.clone(),
                body: sanitize_field(headline.trim()),
            },
            baseline.escalated(NotificationUrgency::from_summary(&urgency)),
        ),
        _ => (plain, baseline),
    }
}

/// Invoke the `oneshot/notification-summary` pipeline and extract its headline
/// plus coarse urgency (`normal | attention`). Returns `None` on any error or a
/// non-`ok` result; a missing urgency field degrades to `"normal"`.
#[allow(clippy::too_many_arguments)]
fn summary_headline(
    project_root: &str,
    event: NotificationEvent,
    project: &str,
    session_title: &str,
    detail: Option<&str>,
    model: &str,
    session_route: Option<(&str, &str)>,
    runner: &dyn crate::harn_driver::ModelPipelineRunner,
) -> Option<(String, String)> {
    use serde_json::{json, Map, Value};

    let mut extra: Map<String, Value> = Map::new();
    extra.insert("event".to_string(), json!(summary_event_key(event)));
    extra.insert("project".to_string(), json!(project));
    extra.insert("session_title".to_string(), json!(session_title));
    extra.insert("model".to_string(), json!(model));
    crate::session_title::insert_session_route(&mut extra, session_route);
    if let Some(detail) = detail.map(str::trim).filter(|value| !value.is_empty()) {
        let key = if matches!(event, NotificationEvent::NeedsInput) {
            "pending_question"
        } else {
            "last_message"
        };
        extra.insert(key.to_string(), json!(detail));
    }

    // `run_pipeline` returns the pipeline's result object (`{ ok, headline,
    // urgency }`) directly: the bare object has no `data` wrapper, so the harn
    // envelope parser passes it through unchanged.
    let args = ["--json".to_string()];
    let value = crate::harn_driver::run_model_pipeline(
        project_root,
        "notification-summary",
        &args,
        true,
        &extra,
        runner,
    )
    .ok()?;
    if !value.get("ok").and_then(Value::as_bool).unwrap_or(false) {
        return None;
    }
    let headline = value.get("headline").and_then(Value::as_str)?.to_string();
    let urgency = value
        .get("urgency")
        .and_then(Value::as_str)
        .unwrap_or("normal")
        .to_string();
    Some((headline, urgency))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completed_delivery_is_measured_and_tui_delivery_stays_detached() {
        let finished = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let observed = finished.clone();
        let coordinator = Notifier::for_surface(NotificationSurface::Coordinator, true);
        let (release, wait) = std::sync::mpsc::sync_channel(0);
        let (started, entered) = std::sync::mpsc::channel();
        let task = coordinator
            .native
            .context
            .dispatch("fixture-coordinator", move || {
                started.send(()).unwrap();
                wait.recv().unwrap();
                observed.store(true, std::sync::atomic::Ordering::Release);
            })
            .unwrap();
        entered.recv().unwrap();
        assert!(!finished.load(std::sync::atomic::Ordering::Acquire));
        release.send(()).unwrap();
        task.join().unwrap();
        let report = coordinator.native.context.finish(Duration::ZERO);
        assert_eq!(
            report,
            NotificationDeliveryReport {
                attempted: 1,
                completed: 1,
                pending: 0,
                unavailable: 0
            }
        );
        assert!(finished.load(std::sync::atomic::Ordering::Acquire));
        let (release, wait) = std::sync::mpsc::sync_channel(0);
        let (sent, received) = std::sync::mpsc::channel();
        let task = DeliveryContext::default()
            .dispatch("fixture-interactive", move || {
                wait.recv().unwrap();
                sent.send(()).unwrap();
            })
            .unwrap();
        assert!(DeliveryContext::default().tasks.is_none());
        assert!(received.try_recv().is_err());
        release.send(()).unwrap();
        received.recv().unwrap();
        task.join().unwrap();
    }

    #[test]
    fn held_delivery_is_pending_and_a_cloned_observer_cannot_admit_after_finish() {
        let notifier = Notifier::for_surface(NotificationSurface::Coordinator, true);
        let late = notifier.clone();
        let (started, entered) = mpsc::channel();
        let (release, wait) = mpsc::channel();
        let task = notifier
            .native
            .context
            .dispatch("held-delivery", move || {
                started.send(()).unwrap();
                wait.recv().unwrap();
            })
            .unwrap();
        entered.recv().unwrap();
        let report = notifier.native.context.finish(Duration::ZERO);
        assert_eq!(
            report,
            NotificationDeliveryReport {
                attempted: 1,
                completed: 0,
                pending: 1,
                unavailable: 0
            }
        );
        assert!(late
            .native
            .context
            .dispatch("late-delivery", || panic!("closed delivery ran"))
            .is_none());
        release.send(()).unwrap();
        task.join().unwrap();
        assert_eq!(
            notifier.native.context.finish(Duration::ZERO),
            report,
            "a second finish must retain the measured pending shutdown observation"
        );
    }

    #[test]
    fn a_held_backend_cannot_hold_a_coordinator_process_open() {
        const HELPER: &str = "BURIN_NOTIFICATION_HELD_HELPER";
        const TEST: &str =
            "notification_delivery::tests::a_held_backend_cannot_hold_a_coordinator_process_open";
        if std::env::var(HELPER).as_deref() == Ok(TEST)
            && std::env::args().any(|argument| argument == "--exact")
            && std::env::args().any(|argument| argument == TEST)
        {
            let notifier = Notifier::for_surface(NotificationSurface::Coordinator, true);
            let (started, entered) = mpsc::channel();
            let _ = notifier
                .native
                .context
                .dispatch("held-native-backend", move || {
                    use std::io::Read;
                    started.send(()).unwrap();
                    let _ = std::io::stdin().read(&mut [0]);
                });
            entered.recv().unwrap();
            let report = notifier.native.context.finish(Duration::ZERO);
            assert_eq!(report.attempted, 1);
            assert_eq!(report.pending, 1);
            println!(
                "\nnotification-exit-receipt={}",
                serde_json::json!({"attempted": report.attempted, "pending": report.pending})
            );
            std::io::Write::flush(&mut std::io::stdout()).unwrap();
            std::process::exit(0);
        }
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", TEST, "--nocapture", "--test-threads=1"])
            .env(HELPER, TEST)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let held_input = child.stdin.take().unwrap();
        let output = child.wait_with_output().unwrap();
        drop(held_input);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout = String::from_utf8(output.stdout).unwrap();
        let receipts: Vec<_> = stdout
            .lines()
            .filter_map(|line| line.strip_prefix("notification-exit-receipt="))
            .collect();
        assert_eq!(receipts.len(), 1, "{stdout}");
        let receipt: serde_json::Value = serde_json::from_str(receipts[0]).unwrap();
        assert_eq!(receipt, serde_json::json!({"attempted": 1, "pending": 1}));
    }

    #[test]
    fn summary_event_key_maps_events() {
        assert_eq!(
            summary_event_key(NotificationEvent::TurnComplete),
            "turn_complete"
        );
        assert_eq!(summary_event_key(NotificationEvent::Failed), "failed");
        assert_eq!(
            summary_event_key(NotificationEvent::NeedsInput),
            "needs_input"
        );
    }

    #[test]
    fn bell_is_a_single_bel() {
        assert_eq!(bell_sequence(), "\u{07}");
    }

    #[test]
    fn system_sound_is_pleasant_and_event_appropriate() {
        // The tone-per-event choice is a single source of truth:
        // a bright chime on completion, a gentle nudge on needs-input, and the
        // conventional subdued error tone on failure. All are stock macOS sounds.
        assert_eq!(
            system_sound_file(NotificationEvent::TurnComplete),
            "/System/Library/Sounds/Glass.aiff"
        );
        assert_eq!(
            system_sound_file(NotificationEvent::NeedsInput),
            "/System/Library/Sounds/Ping.aiff"
        );
        assert_eq!(
            system_sound_file(NotificationEvent::Failed),
            "/System/Library/Sounds/Basso.aiff"
        );
    }

    #[test]
    fn osc9_wraps_body() {
        assert_eq!(osc9_sequence("ready"), "\u{1b}]9;ready\u{07}");
    }

    #[test]
    fn osc777_carries_title_and_body() {
        assert_eq!(
            osc777_sequence("Burin", "ready"),
            "\u{1b}]777;notify;Burin;ready\u{07}"
        );
    }

    #[test]
    fn osc0_sets_title() {
        assert_eq!(osc0_title_sequence("Burin"), "\u{1b}]0;Burin\u{07}");
    }

    #[test]
    fn base_title_is_scope_without_ready_glyph() {
        assert_eq!(base_title("burin-code"), "burin-code");
        assert_eq!(base_title(""), "Burin session");

        let cleared = osc0_title_sequence(&base_title("burin-code"));
        assert_eq!(cleared, "\u{1b}]0;burin-code\u{07}");
        assert!(!cleared.contains("23;2t"));
        assert!(!cleared.contains('\u{25cf}'));
    }

    #[test]
    fn ready_indicator_title_by_event() {
        assert_eq!(
            ready_indicator_title(NotificationEvent::TurnComplete, "burin-code"),
            Some("● burin-code — ready".to_string())
        );
        assert_eq!(
            ready_indicator_title(NotificationEvent::NeedsInput, "burin-code"),
            Some("● burin-code — needs input".to_string())
        );
        // A failed turn surfaces only as a toast, never a lingering tab title.
        assert_eq!(
            ready_indicator_title(NotificationEvent::Failed, "burin-code"),
            None
        );
        // Empty project falls back to the shared "Burin session" scope.
        assert_eq!(
            ready_indicator_title(NotificationEvent::TurnComplete, ""),
            Some("● Burin session — ready".to_string())
        );
    }

    #[test]
    fn ready_indicator_title_is_sanitized_when_emitted() {
        // The builder itself carries the raw scope; the OSC 0 wrapper sanitizes
        // it so an injected `;`/BEL can't break out of the title frame.
        let title = ready_indicator_title(NotificationEvent::NeedsInput, "proj;x\u{07}").unwrap();
        let sequence = osc0_title_sequence(&title);
        assert_eq!(sequence.matches('\u{07}').count(), 1);
        assert!(sequence.ends_with('\u{07}'));
        assert!(!sequence.contains("proj;x"));
    }

    #[test]
    fn sanitize_neutralizes_delimiters_and_control_chars() {
        // A `;` would split an OSC 777 field; a BEL/ESC would end the frame early.
        let dirty = "proj;name\u{07}\u{1b}\nline";
        let clean = sanitize_field(dirty);
        assert!(!clean.contains(';'));
        assert!(!clean.contains('\u{07}'));
        assert!(!clean.contains('\u{1b}'));
        assert!(!clean.contains('\n'));
        assert_eq!(clean, "proj,name   line");
    }

    #[test]
    fn injection_attempt_cannot_escape_osc_frame() {
        // A body that tries to close the OSC frame and inject a new command must
        // stay inside a single frame after sanitization.
        let malicious = "ok\u{07}\u{1b}]0;pwned";
        let sequence = osc9_sequence(malicious);
        // Exactly one BEL terminator (the one we appended), none injected.
        assert_eq!(sequence.matches('\u{07}').count(), 1);
        assert!(sequence.ends_with('\u{07}'));
        assert!(!sequence.contains("]0;pwned"));
    }

    #[test]
    fn message_bodies_match_shared_wording() {
        let complete = NotificationMessage::for_event(
            NotificationEvent::TurnComplete,
            "burin-code",
            "fix bug",
        );
        assert_eq!(complete.title, "Burin Code");
        assert_eq!(complete.body, "burin-code, fix bug: ready");

        let needs =
            NotificationMessage::for_event(NotificationEvent::NeedsInput, "burin-code", "fix bug");
        assert_eq!(needs.body, "burin-code, fix bug: waiting for your input");

        let failed =
            NotificationMessage::for_event(NotificationEvent::Failed, "burin-code", "fix bug");
        assert_eq!(failed.body, "burin-code, fix bug: turn failed");
    }

    #[test]
    fn lane_blocked_body_states_the_block_and_the_next_step() {
        let message = NotificationMessage::for_lane_blocked("burin-code", "the release build");
        assert_eq!(message.title, "Burin Code");
        assert_eq!(
            message.body,
            "burin-code: lane stopped, blocked on the release build. \
             It needs you before it can continue."
        );
        // Regression guard for #6349: "ripcord" is the internal name of the
        // outbox signal and must never reach a notification.
        assert!(!message.body.contains("ripcord"));
        assert!(!message.body.contains("blocked upstream"));
    }

    #[test]
    fn lane_blocked_body_names_a_topic_even_when_the_lane_gave_none() {
        for topic in ["", "   "] {
            let message = NotificationMessage::for_lane_blocked("burin-code", topic);
            assert_eq!(
                message.body,
                "burin-code: lane stopped, blocked on something upstream. \
                 It needs you before it can continue."
            );
        }
    }

    #[test]
    fn urgency_baseline_by_event() {
        assert_eq!(
            NotificationUrgency::for_event(NotificationEvent::NeedsInput),
            NotificationUrgency::Attention
        );
        assert_eq!(
            NotificationUrgency::for_event(NotificationEvent::TurnComplete),
            NotificationUrgency::Normal
        );
        assert_eq!(
            NotificationUrgency::for_event(NotificationEvent::Failed),
            NotificationUrgency::Normal
        );
    }

    #[test]
    fn urgency_from_summary_defaults_to_normal() {
        assert_eq!(
            NotificationUrgency::from_summary("attention"),
            NotificationUrgency::Attention
        );
        assert_eq!(
            NotificationUrgency::from_summary("ATTENTION"),
            NotificationUrgency::Attention
        );
        assert_eq!(
            NotificationUrgency::from_summary("normal"),
            NotificationUrgency::Normal
        );
        assert_eq!(
            NotificationUrgency::from_summary("whatever"),
            NotificationUrgency::Normal
        );
    }

    #[test]
    fn urgency_escalation_never_lowers_baseline() {
        // A normal summary must not quiet the needs-input baseline.
        assert_eq!(
            NotificationUrgency::Attention.escalated(NotificationUrgency::Normal),
            NotificationUrgency::Attention
        );
        assert_eq!(
            NotificationUrgency::Normal.escalated(NotificationUrgency::Attention),
            NotificationUrgency::Attention
        );
        assert_eq!(
            NotificationUrgency::Normal.escalated(NotificationUrgency::Normal),
            NotificationUrgency::Normal
        );
    }

    #[test]
    fn scope_tolerates_empty_identity() {
        assert_eq!(describe_scope("", ""), "Burin session");
        assert_eq!(describe_scope("proj", ""), "proj");
        assert_eq!(describe_scope("", "title"), "title");
        assert_eq!(describe_scope("proj", "title"), "proj, title");
    }

    /// Every environment variable the routing helpers consult. Tests clear all
    /// of these before setting the ones under test so a stray inherited var (or
    /// the real terminal the suite runs in) can't leak into an assertion.
    const ROUTING_ENV_KEYS: &[&str] = &[
        "SSH_CONNECTION",
        "SSH_TTY",
        "SSH_CLIENT",
        "TERM_PROGRAM",
        "TERM",
        "KITTY_WINDOW_ID",
        "GHOSTTY_RESOURCES_DIR",
        "GHOSTTY_BIN_DIR",
        "WEZTERM_PANE",
    ];

    /// Run `body` with the routing env cleared and `vars` applied, restoring the
    /// prior environment afterwards under the shared process-environment guard.
    fn with_routing_env(vars: &[(&str, &str)], body: impl FnOnce()) {
        let environment = crate::test_env::EnvGuard::new(ROUTING_ENV_KEYS);
        for (key, value) in vars {
            environment.set(key, value);
        }
        body();
    }

    #[test]
    fn terminal_supports_osc_matches_term_program() {
        with_routing_env(&[("TERM_PROGRAM", "ghostty")], || {
            assert!(terminal_supports_osc());
        });
        // Case-insensitive on the well-known identifiers.
        with_routing_env(&[("TERM_PROGRAM", "iTerm.app")], || {
            assert!(terminal_supports_osc());
        });
        with_routing_env(&[("TERM_PROGRAM", "WEZTERM")], || {
            assert!(terminal_supports_osc());
        });
        with_routing_env(&[("TERM_PROGRAM", "vscode")], || {
            assert!(terminal_supports_osc());
        });
    }

    #[test]
    fn terminal_supports_osc_matches_kitty_via_term() {
        with_routing_env(&[("TERM", "xterm-kitty")], || {
            assert!(terminal_supports_osc());
        });
    }

    #[test]
    fn terminal_supports_osc_matches_marker_vars() {
        with_routing_env(&[("KITTY_WINDOW_ID", "1")], || {
            assert!(terminal_supports_osc());
        });
        with_routing_env(&[("WEZTERM_PANE", "0")], || {
            assert!(terminal_supports_osc());
        });
        with_routing_env(&[("GHOSTTY_BIN_DIR", "/opt/ghostty/bin")], || {
            assert!(terminal_supports_osc());
        });
    }

    #[test]
    fn terminal_supports_osc_false_for_plain_terminal() {
        with_routing_env(&[("TERM", "xterm-256color")], || {
            assert!(!terminal_supports_osc());
        });
        // An empty marker var must not count as "set".
        with_routing_env(
            &[("TERM", "xterm-256color"), ("KITTY_WINDOW_ID", "")],
            || {
                assert!(!terminal_supports_osc());
            },
        );
    }

    #[test]
    fn prefer_terminal_notification_true_over_ssh() {
        with_routing_env(&[("SSH_CONNECTION", "1.2.3.4 22 5.6.7.8 22")], || {
            assert!(prefer_terminal_notification());
        });
    }

    #[test]
    fn prefer_terminal_notification_true_for_osc_terminal() {
        with_routing_env(&[("TERM_PROGRAM", "ghostty")], || {
            assert!(prefer_terminal_notification());
        });
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn prefer_terminal_notification_true_on_macos_regardless() {
        // macOS: a non-bundled CLI cannot post a notify-rust toast, so we take
        // the terminal path even with no SSH and an unknown terminal.
        with_routing_env(&[("TERM", "xterm-256color")], || {
            assert!(prefer_terminal_notification());
        });
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn prefer_terminal_notification_false_for_plain_local_non_macos() {
        // Linux/Windows local on an unknown terminal: notify-rust integrates
        // with the desktop environment, so keep the native path.
        with_routing_env(&[("TERM", "xterm-256color")], || {
            assert!(!prefer_terminal_notification());
        });
    }

    #[test]
    fn notifications_are_muted_under_test_cfg() {
        // The crate's own tests compile with `cfg!(test)`, so the class gate is
        // always closed here: `cargo test` can never ding a real terminal, spawn
        // `afplay`, or write a bell/OSC frame. If someone removes the `cfg!(test)`
        // arm, this fails and the regression is caught before it reaches CI.
        assert!(notifications_muted());
    }

    /// A config with every channel armed, so exercising the delivery entry
    /// points below drives the bell, desktop (terminal + native), sound, and
    /// ready-indicator leaves — all of which must stay inert under test.
    fn config_with_all_channels_on() -> NotificationConfig {
        NotificationConfig {
            enabled: true,
            events: crate::notification_config::NotificationEvents {
                turn_complete: true,
                needs_input: true,
                failed: true,
            },
            channels: NotificationChannels {
                desktop: true,
                sound: true,
                bell: true,
            },
            only_when_unfocused: false,
            min_turn_seconds: 0,
            summary: Default::default(),
        }
    }

    #[test]
    fn delivery_entry_points_are_inert_and_panic_free_under_test() {
        // Regression guard: exercise the REAL delivery entry points with every
        // channel enabled. Under test the class gate short-circuits every leaf,
        // so these must complete without panicking AND without any OS/terminal
        // side-effect (no afplay, no bell, no toast). `notifications_muted()` is
        // the observable that proves the short-circuit is in force.
        assert!(notifications_muted());

        let notifier = Notifier::new();
        let config = config_with_all_channels_on();

        // `/notify test` entry point: forces every channel, ignoring the gates.
        notifier.fire_test(&config, "proj", "sess");

        // Turn-lifecycle entry point: focused=false + elapsed above the floor so
        // every gate passes and `deliver` runs for real.
        notifier.maybe_notify(
            &config,
            NotificationEvent::TurnComplete,
            false,
            60,
            "proj",
            "sess",
        );
        notifier.maybe_notify(
            &config,
            NotificationEvent::NeedsInput,
            false,
            60,
            "proj",
            "sess",
        );

        // Ready-indicator OSC writes reach `write_raw` without going through
        // `deliver`; they must be inert under the same gate.
        let _ = notifier.set_ready_indicator(NotificationEvent::TurnComplete, "proj");
        notifier.clear_ready_indicator("proj");

        // Direct message delivery (summary path) is inert too.
        let message =
            NotificationMessage::for_event(NotificationEvent::TurnComplete, "proj", "sess");
        notifier.deliver_message(
            &message,
            &config.channels,
            NotificationEvent::TurnComplete,
            NotificationUrgency::Normal,
        );
    }
}
