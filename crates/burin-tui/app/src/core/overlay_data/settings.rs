//! Navigable, edit-in-place Settings overlay data (`/settings`).
//!
//! Replaces the old static `/settings` text report with a single modal home for
//! every user-facing preference. The pane owns the two persisted config
//! snapshots it edits — `SessionConfig` (`tui.session.*`) and
//! `NotificationConfig` (top-level `notifications.*`) — plus a display-only
//! mirror of the session-runtime settings (mode, theme, model, approval, apply
//! mode, spend limit, accessibility, debug, verbose) so they live in the same
//! home. The config snapshots are mutated in place and persisted by the app
//! layer on every change; the runtime mirror is re-seeded from the live [`App`]
//! after each runtime edit (those are applied through the app's existing
//! setters, which own the typed enums / side effects).
//!
//! The pane is intentionally self-contained and pure: it holds all the state a
//! render needs, so a default pane renders default values (used by the view
//! snapshot tests) and the cursor / edit logic is unit-testable without a
//! terminal.

use burin_tui_engine::SandboxProfileChoice;
use burin_tui_permissions::permission_policy::{
    approval_rung_by_name, approval_rung_names, default_interactive_rung,
    interactive_approval_rungs,
};
use burin_tui_util::notification_config::NotificationConfig;
use burin_tui_util::privacy_profile::{InferenceReach, InvalidPrivacyProfile, PrivacyProfile};
use burin_tui_util::session_config::{
    MidTurnDelivery, MidTurnDeliverySetting, SandboxProfileSetting, SessionConfig,
};
use burin_tui_util::session_title_config::{SessionTitleConfig, SessionTitleMode};

/// A logical group of settings. Sections render in this order; `/notify`
/// deep-links to [`SettingsSection::Notifications`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsSection {
    Privacy,
    Notifications,
    Agent,
    Appearance,
    Guard,
    Session,
}

/// Stable identifier for every editable row, so the app's key handler can map
/// the focused row onto a concrete config field / runtime setter.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsFieldId {
    InferenceDestination,
    TrainingDiscounts,
    // Notifications (`notifications.*`)
    NotifEnabled,
    NotifTurnComplete,
    NotifNeedsInput,
    NotifFailed,
    NotifDesktop,
    NotifSound,
    NotifBell,
    NotifOnlyUnfocused,
    NotifMinTurnSeconds,
    NotifSummaryEnabled,
    NotifSummaryModel,
    // Agent & model (runtime)
    Mode,
    Model,
    Approval,
    ApplyMode,
    SpendLimit,
    // Editor & appearance
    Theme,
    Accessibility,
    Verbose,
    Density,
    StatusLine,
    Debug,
    // Guard (`tui.session.*`)
    SecurityMode,
    GuardModel,
    // Session (`tui.session.*`)
    Language,
    GitCheckpoint,
    MidTurnDelivery,
    SandboxProfile,
    ProjectPermissions,
    WorkspaceTrust,
    // Session names (top-level `sessionTitles.*`)
    SessionNameMode,
    SessionNameModel,
}

impl SettingsFieldId {
    /// Which config surface (if any) this field persists into. Runtime fields
    /// return `None` — they are applied through the app's own setters.
    pub fn surface(self) -> SettingsSurface {
        use SettingsFieldId::*;
        match self {
            InferenceDestination | TrainingDiscounts => SettingsSurface::Privacy,
            NotifEnabled | NotifTurnComplete | NotifNeedsInput | NotifFailed | NotifDesktop
            | NotifSound | NotifBell | NotifOnlyUnfocused | NotifMinTurnSeconds
            | NotifSummaryEnabled | NotifSummaryModel => SettingsSurface::Notifications,
            SecurityMode | GuardModel | Language | GitCheckpoint | MidTurnDelivery
            | SandboxProfile => SettingsSurface::Session,
            SessionNameMode | SessionNameModel => SettingsSurface::SessionTitles,
            // Density and the status line are applied to the live session and
            // then remembered in `~/.burin/config.json` by their own arm, the
            // way Accessibility already is. They were classified as Session
            // for a while on the theory that Runtime never writes; that
            // theory was false (Accessibility writes), and the misfiling made
            // both rows inert, because the Session path asks the pane to
            // adjust a field the pane does not own (bc#8751 review).
            Mode | Model | ApplyMode | SpendLimit | Theme | Accessibility | Verbose | Density
            | StatusLine | Debug | ProjectPermissions | WorkspaceTrust => SettingsSurface::Runtime,
            // Approval writes `tui.session.approvalRung` as well as changing
            // the running session, so it rides the Session surface (bc#8752).
            // Persisting it is the point: a rung a person re-picks every
            // session is the complaint the issue was filed about.
            Approval => SettingsSurface::Session,
        }
    }

    /// A free-text field edited through an inline buffer (type / Backspace /
    /// Enter). Everything else toggles or cycles.
    pub fn is_text(self) -> bool {
        matches!(
            self,
            SettingsFieldId::NotifSummaryModel
                | SettingsFieldId::SessionNameModel
                | SettingsFieldId::GuardModel
        )
    }

    /// The dotted, `camelCase` JSON leaf path this row edits within its persisted
    /// surface (`notifications.*` or `tui.session.*`), or `None` for runtime rows
    /// that carry no config key. This is the single source of truth linking an
    /// overlay row to a config field; the `overlay_covers_every_persisted_field`
    /// drift guard uses it to prove every serialized config key has a row.
    pub fn config_key(self) -> Option<&'static str> {
        use SettingsFieldId::*;
        Some(match self {
            InferenceDestination => "inferenceReach",
            TrainingDiscounts => "allowTrainingDiscounts",
            // notifications.*
            NotifEnabled => "enabled",
            NotifTurnComplete => "events.turnComplete",
            NotifNeedsInput => "events.needsInput",
            NotifFailed => "events.failed",
            NotifDesktop => "channels.desktop",
            NotifSound => "channels.sound",
            NotifBell => "channels.bell",
            NotifOnlyUnfocused => "onlyWhenUnfocused",
            NotifMinTurnSeconds => "minTurnSeconds",
            NotifSummaryEnabled => "summary.enabled",
            NotifSummaryModel => "summary.model",
            // tui.session.*
            SecurityMode => "securityMode",
            GuardModel => "guardModel",
            Language => "conversationLanguage",
            GitCheckpoint => "gitCheckpoint",
            MidTurnDelivery => "midTurnDelivery",
            SandboxProfile => "sandboxProfile",
            Approval => "approvalRung",
            // sessionTitles.*
            SessionNameMode => "mode",
            SessionNameModel => "model",
            // Runtime rows are applied through the app's setters, not persisted
            // into these two config documents.
            Mode | Model | ApplyMode | SpendLimit | Theme | Accessibility | Verbose | Density
            | StatusLine | Debug | ProjectPermissions | WorkspaceTrust => return None,
        })
    }

    /// An informational deep-link row (no in-place edit); `Enter` routes to the
    /// dedicated flow.
    pub fn is_action(self) -> bool {
        matches!(
            self,
            SettingsFieldId::Model
                | SettingsFieldId::ApplyMode
                | SettingsFieldId::SpendLimit
                | SettingsFieldId::ProjectPermissions
                | SettingsFieldId::WorkspaceTrust
        )
    }
}

/// Where an edited field is persisted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsSurface {
    /// Shared top-level `privacy.*`; requires an owned runtime transition.
    Privacy,
    /// `tui.session.*` — persist [`SettingsPane::session`].
    Session,
    /// top-level `notifications.*` — persist [`SettingsPane::notifications`].
    Notifications,
    /// top-level `sessionTitles.*` — persist [`SettingsPane::session_titles`].
    SessionTitles,
    /// Applied through the app's own setters, which also own whatever
    /// persistence the setting has (some write a `tui.*` leaf, some nothing).
    /// The pane never mutates these; it only mirrors them.
    Runtime,
}

/// How a row renders / behaves.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsKind {
    Bool,
    Enum,
    Number,
    Text,
    Action,
}

/// A single rendered row: label, value, id, kind. Rebuilt on demand from the
/// pane's snapshots so draw and navigation share one source of truth.
#[derive(Clone, Debug)]
pub struct SettingsRowView {
    pub id: SettingsFieldId,
    pub label: &'static str,
    pub value: String,
    pub kind: SettingsKind,
}

/// A titled group of rows.
#[derive(Clone, Debug)]
pub struct SettingsSectionView {
    pub section: SettingsSection,
    pub title: &'static str,
    pub rows: Vec<SettingsRowView>,
}

/// Display-only mirror of the session-runtime settings (applied through the
/// app's existing typed setters). Strings so the pane stays decoupled from the
/// runtime enum crates.
#[derive(Clone, Debug, Default)]
pub struct SettingsRuntimeView {
    pub mode: String,
    pub theme: String,
    pub model_label: String,
    pub approval: String,
    /// The mid-turn delivery actually in force this session, resolved from
    /// config. Projected beside `approval` so a session that fell back to the
    /// default after a bad config value still shows what it is really doing.
    pub mid_turn_delivery: String,
    pub apply_mode: String,
    pub accessibility: String,
    pub spend_limit: String,
    pub verbose: bool,
    pub density: burin_tui_state::TranscriptDensity,
    pub status_line_detail: burin_tui_state::StatusLineDetail,
    pub debug: bool,
}

/// Ordered conversation-language codes for the [`SettingsFieldId::Language`]
/// cycle. The empty string is "default English" (stored as `None`).
const LANGUAGE_CYCLE: &[&str] = &[
    "", "fr", "es", "de", "it", "pt", "ja", "ko", "zh-Hans", "zh-Hant",
];

/// Ordered security modes for the cycle (`""` = runtime default / `None`).
const SECURITY_MODE_CYCLE: &[&str] = &["", "spotlight", "strict", "local-ml", "off"];

/// Ordered mid-turn delivery modes for the cycle, unset first (the default
/// `steer`, stored as `None`) so an untouched config keeps the behavior every
/// build before this setting had.
///
/// Typed rather than string-keyed: the cycle and the config decode the same
/// three values, so a mode cannot exist in one and not the other.
const MID_TURN_DELIVERY_CYCLE: &[Option<MidTurnDelivery>] = &[
    None,
    Some(MidTurnDelivery::Steer),
    Some(MidTurnDelivery::Interrupt),
    Some(MidTurnDelivery::Queue),
];

/// Every product profile the registry defines, preceded by the unset value
/// that means the confined default.
///
/// Built from [`SandboxProfileChoice::ALL`] rather than written out, because
/// the written-out version is what bc#8381 was: `spec/sandbox-profile-mapping.toml`
/// gained a `review` row, the resolver and both generated projections learned
/// it, and this list still offered two values, so the profile was unreachable
/// from the one surface whose job is choosing it.
fn sandbox_profile_cycle() -> Vec<&'static str> {
    let mut cycle = vec![""];
    cycle.extend(
        SandboxProfileChoice::ALL
            .iter()
            .map(|choice| choice.as_str()),
    );
    cycle
}

/// The profile names a refusal message offers, as `worktree, review or
/// unrestricted`. Read from the same list the cycle uses, so a value the UI can
/// reach is never missing from the sentence that rejects a bad one.
fn spellable_sandbox_profiles() -> String {
    let names: Vec<&str> = SandboxProfileChoice::ALL
        .iter()
        .map(|choice| choice.as_str())
        .collect();
    match names.split_last() {
        Some((last, [])) => (*last).to_string(),
        Some((last, rest)) => format!("{} or {last}", rest.join(", ")),
        None => String::new(),
    }
}

const MIN_TURN_STEP: u64 = 5;

/// Owned Settings-overlay state: the two persisted config snapshots, the
/// runtime mirror, the flat row cursor, and an in-progress text-edit buffer.
#[derive(Clone, Debug, Default)]
pub struct SettingsPane {
    pub privacy: Option<PrivacyProfile>,
    pub privacy_invalid: bool,
    pub session: SessionConfig,
    pub notifications: NotificationConfig,
    pub session_titles: SessionTitleConfig,
    pub runtime: SettingsRuntimeView,
    /// Harn's data-controls preview for the selected route, re-read on open.
    /// An error means the privacy profile is damaged and inference refuses.
    pub data_controls: Option<
        Result<
            burin_tui_engine::DataControlsPreview,
            burin_tui_util::privacy_profile::InvalidPrivacyProfile,
        >,
    >,
    cursor: usize,
    editing: Option<String>,
    privacy_only: bool,
}

impl SettingsPane {
    pub fn show_privacy_only(&mut self) {
        self.privacy_only = true;
        self.cursor = 0;
        self.editing = None;
    }

    pub fn show_all_sections(&mut self) {
        self.privacy_only = false;
        self.clamp_cursor();
    }

    pub fn is_privacy_only(&self) -> bool {
        self.privacy_only
    }

    pub fn set_privacy(&mut self, profile: Result<Option<PrivacyProfile>, InvalidPrivacyProfile>) {
        self.privacy_invalid = profile.is_err();
        self.privacy = profile.ok().flatten();
    }

    /// Seed the persisted config snapshots (read from disk by the app on open).
    pub fn set_config(
        &mut self,
        session: SessionConfig,
        notifications: NotificationConfig,
        session_titles: SessionTitleConfig,
    ) {
        self.session = session;
        self.notifications = notifications;
        self.session_titles = session_titles;
        self.clamp_cursor();
    }

    /// Replace the runtime mirror (re-seeded on open and after each runtime
    /// edit).
    pub fn set_runtime(&mut self, runtime: SettingsRuntimeView) {
        self.runtime = runtime;
    }

    /// Move the cursor to the row for `id`, if the pane shows one.
    pub fn focus_field(&mut self, id: SettingsFieldId) {
        if let Some(index) = self.flat_rows().iter().position(|row| row.id == id) {
            self.cursor = index;
            self.editing = None;
        }
    }

    /// Move the cursor to the first row of `section` (used by `/notify`).
    pub fn focus_section(&mut self, section: SettingsSection) {
        let mut index = 0;
        for group in self.sections() {
            for _ in &group.rows {
                if group.section == section {
                    self.cursor = index;
                    self.editing = None;
                    return;
                }
                index += 1;
            }
        }
    }

    /// Build the full section/row model from the current snapshots.
    pub fn sections(&self) -> Vec<SettingsSectionView> {
        if self.privacy_only {
            return vec![SettingsSectionView {
                section: SettingsSection::Privacy,
                title: burin_tui_util::localization::translate("AI privacy"),
                rows: self.privacy_rows().into_iter().take(1).collect(),
            }];
        }
        vec![
            SettingsSectionView {
                section: SettingsSection::Privacy,
                title: burin_tui_util::localization::translate("AI privacy"),
                rows: self.privacy_rows(),
            },
            SettingsSectionView {
                section: SettingsSection::Notifications,
                title: burin_tui_util::localization::translate("Notifications"),
                rows: self.notification_rows(),
            },
            SettingsSectionView {
                section: SettingsSection::Agent,
                title: burin_tui_util::localization::translate("Agent & model"),
                rows: self.agent_rows(),
            },
            SettingsSectionView {
                section: SettingsSection::Appearance,
                title: burin_tui_util::localization::translate("Editor & appearance"),
                rows: self.appearance_rows(),
            },
            SettingsSectionView {
                section: SettingsSection::Guard,
                title: burin_tui_util::localization::translate("Guard"),
                rows: self.guard_rows(),
            },
            SettingsSectionView {
                section: SettingsSection::Session,
                title: burin_tui_util::localization::translate("Session"),
                rows: self.session_rows(),
            },
        ]
    }

    /// Flattened rows across every section, in render order.
    fn flat_rows(&self) -> Vec<SettingsRowView> {
        self.sections()
            .into_iter()
            .flat_map(|group| group.rows)
            .collect()
    }

    /// Total editable rows.
    pub fn row_count(&self) -> usize {
        self.sections().iter().map(|group| group.rows.len()).sum()
    }

    /// The flat cursor index (clamped to the current row set).
    pub fn cursor(&self) -> usize {
        self.cursor.min(self.row_count().saturating_sub(1))
    }

    /// Whether a free-text field is mid-edit.
    pub fn is_editing(&self) -> bool {
        self.editing.is_some()
    }

    /// The in-progress edit buffer, if any (for cursor rendering).
    pub fn edit_buffer(&self) -> Option<&str> {
        self.editing.as_deref()
    }

    /// The id of the focused row, if any rows exist.
    pub fn focused_id(&self) -> Option<SettingsFieldId> {
        self.flat_rows().get(self.cursor()).map(|row| row.id)
    }

    /// The kind of the focused row, if any rows exist.
    pub fn focused_kind(&self) -> Option<SettingsKind> {
        self.flat_rows().get(self.cursor()).map(|row| row.kind)
    }

    /// When the focused row is a boolean, its current on/off state; otherwise
    /// `None`. The key handler uses `Some(_)` to route Space/Enter to a toggle,
    /// and the toggle uses the value to pick the flip direction.
    pub fn focused_bool(&self) -> Option<bool> {
        let row = self.flat_rows().into_iter().nth(self.cursor())?;
        if row.kind != SettingsKind::Bool {
            return None;
        }
        Some(row.value.starts_with("[x]"))
    }

    /// Move the row cursor by a signed delta, clamped. Cancels any pending
    /// text edit.
    pub fn move_cursor(&mut self, delta: i32) {
        let count = self.row_count();
        if count == 0 {
            return;
        }
        self.editing = None;
        let next = (self.cursor() as i64 + i64::from(delta)).clamp(0, count as i64 - 1);
        self.cursor = next as usize;
    }

    fn clamp_cursor(&mut self) {
        let count = self.row_count();
        self.cursor = self.cursor.min(count.saturating_sub(1));
    }

    /// Adjust the focused config-backed field by `delta` (`+1` = next / on,
    /// `-1` = prev / off). Returns the surface to persist, or `None` for a
    /// no-op (runtime / text / action fields, or no focus). Runtime fields are
    /// applied by the app; text fields are edited through the inline buffer.
    pub fn adjust(&mut self, delta: i32) -> Option<SettingsSurface> {
        let id = self.focused_id()?;
        if id.is_action() || id.is_text() || id.surface() == SettingsSurface::Runtime {
            return None;
        }
        match id {
            SettingsFieldId::InferenceDestination if !self.privacy_invalid => {
                let choices: &[InferenceReach] = if self.privacy_only {
                    &[InferenceReach::LocalOnly, InferenceReach::AnyHosted]
                } else {
                    &InferenceReach::ALL
                };
                let profile = self.privacy.get_or_insert_with(PrivacyProfile::default);
                let index = choices
                    .iter()
                    .position(|reach| *reach == profile.inference_reach)
                    .unwrap_or_default();
                let next =
                    (index as i64 + i64::from(delta)).clamp(0, choices.len() as i64 - 1) as usize;
                profile.inference_reach = choices[next];
            }
            SettingsFieldId::TrainingDiscounts if !self.privacy_invalid => {
                self.privacy.as_mut()?.allow_training_discounts = delta > 0;
            }
            SettingsFieldId::InferenceDestination | SettingsFieldId::TrainingDiscounts => {
                return None
            }
            SettingsFieldId::NotifEnabled => self.notifications.enabled = delta > 0,
            SettingsFieldId::NotifTurnComplete => {
                self.notifications.events.turn_complete = delta > 0
            }
            SettingsFieldId::NotifNeedsInput => self.notifications.events.needs_input = delta > 0,
            SettingsFieldId::NotifFailed => self.notifications.events.failed = delta > 0,
            SettingsFieldId::NotifDesktop => self.notifications.channels.desktop = delta > 0,
            SettingsFieldId::NotifSound => self.notifications.channels.sound = delta > 0,
            SettingsFieldId::NotifBell => self.notifications.channels.bell = delta > 0,
            SettingsFieldId::NotifOnlyUnfocused => {
                self.notifications.only_when_unfocused = delta > 0
            }
            SettingsFieldId::NotifMinTurnSeconds => {
                self.notifications.min_turn_seconds = step_u64(
                    self.notifications.min_turn_seconds,
                    delta,
                    MIN_TURN_STEP,
                    0,
                    u64::MAX,
                );
            }
            SettingsFieldId::NotifSummaryEnabled => self.notifications.summary.enabled = delta > 0,
            SettingsFieldId::SessionNameMode => {
                self.session_titles.mode = cycle_session_name_mode(self.session_titles.mode, delta);
            }
            SettingsFieldId::SecurityMode => {
                self.session.security_mode = cycle_optional(
                    self.session.security_mode.as_deref(),
                    SECURITY_MODE_CYCLE,
                    delta,
                );
            }
            SettingsFieldId::Language => {
                self.session.conversation_language = cycle_optional(
                    self.session.conversation_language.as_deref(),
                    LANGUAGE_CYCLE,
                    delta,
                );
            }
            SettingsFieldId::GitCheckpoint => {
                self.session.git_checkpoint = Some(delta > 0);
            }
            SettingsFieldId::MidTurnDelivery => {
                self.session.mid_turn_delivery =
                    cycle_mid_turn_delivery(self.session.mid_turn_delivery.as_ref(), delta);
            }
            SettingsFieldId::SandboxProfile => {
                self.session.sandbox_profile = cycle_optional(
                    self.session
                        .sandbox_profile
                        .as_ref()
                        .and_then(SandboxProfileSetting::text),
                    &sandbox_profile_cycle(),
                    delta,
                )
                .map(SandboxProfileSetting::Text);
            }
            SettingsFieldId::Approval => {
                // The cycle is the approval ladder's own order, not a list
                // restated here. While it was restated, this row walked four
                // of the six rungs and the two it skipped were the two no
                // interactive surface could reach at all (bc#8752).
                let names: Vec<&'static str> = interactive_approval_rungs()
                    .into_iter()
                    .map(|rung| rung.name)
                    .collect();
                self.session.approval_rung = cycle_optional(
                    self.session
                        .approval_rung
                        .as_ref()
                        .and_then(serde_json::Value::as_str),
                    &names,
                    delta,
                )
                .map(|name| serde_json::Value::String(name.to_string()));
            }
            // Text / action / runtime handled above.
            SettingsFieldId::NotifSummaryModel
            | SettingsFieldId::SessionNameModel
            | SettingsFieldId::GuardModel
            | SettingsFieldId::Mode
            | SettingsFieldId::Model
            | SettingsFieldId::ApplyMode
            | SettingsFieldId::SpendLimit
            | SettingsFieldId::Theme
            | SettingsFieldId::Accessibility
            | SettingsFieldId::Verbose
            | SettingsFieldId::Density
            | SettingsFieldId::StatusLine
            | SettingsFieldId::Debug
            | SettingsFieldId::ProjectPermissions
            | SettingsFieldId::WorkspaceTrust => return None,
        }
        Some(id.surface())
    }

    /// Begin editing the focused free-text field, seeding the buffer with its
    /// current value. No-op when the focused field is not text.
    pub fn begin_edit(&mut self) {
        let Some(id) = self.focused_id() else {
            return;
        };
        if !id.is_text() {
            return;
        }
        let current = match id {
            SettingsFieldId::NotifSummaryModel => self.notifications.summary.model.clone(),
            SettingsFieldId::SessionNameModel => self.session_titles.model.clone(),
            SettingsFieldId::GuardModel => self.session.guard_model.clone().unwrap_or_default(),
            _ => String::new(),
        };
        self.editing = Some(current);
    }

    /// Append a char to the edit buffer.
    pub fn edit_char(&mut self, c: char) {
        if let Some(buffer) = self.editing.as_mut() {
            buffer.push(c);
        }
    }

    /// Backspace the edit buffer.
    pub fn edit_backspace(&mut self) {
        if let Some(buffer) = self.editing.as_mut() {
            buffer.pop();
        }
    }

    /// Abandon the in-progress edit without persisting.
    pub fn cancel_edit(&mut self) {
        self.editing = None;
    }

    /// Commit the edit buffer into the focused text field. Returns the surface
    /// to persist, or `None` when nothing was being edited.
    pub fn commit_edit(&mut self) -> Option<SettingsSurface> {
        let buffer = self.editing.take()?;
        let id = self.focused_id()?;
        let trimmed = buffer.trim().to_string();
        match id {
            SettingsFieldId::NotifSummaryModel => {
                self.notifications.summary.model = if trimmed.is_empty() {
                    "auto".to_string()
                } else {
                    trimmed
                };
                Some(SettingsSurface::Notifications)
            }
            SettingsFieldId::SessionNameModel => {
                self.session_titles.model = if trimmed.is_empty() {
                    "auto".to_string()
                } else {
                    trimmed
                };
                Some(SettingsSurface::SessionTitles)
            }
            SettingsFieldId::GuardModel => {
                self.session.guard_model = if trimmed.is_empty() {
                    None
                } else {
                    Some(trimmed)
                };
                Some(SettingsSurface::Session)
            }
            _ => None,
        }
    }

    /// The lines the privacy section shows about data handling on the selected
    /// route: the posture Burin's requests carry and what the route declares.
    /// Every fact is Harn's; an unread or unresolved route says so.
    pub fn data_controls_lines(&self) -> Vec<String> {
        let preview = match &self.data_controls {
            None => return vec!["Data posture: not read yet".to_string()],
            Some(Err(_)) => {
                return vec![
                    "Data posture: unreadable. The privacy settings are damaged, so model requests are refused until they are repaired."
                        .to_string(),
                ]
            }
            Some(Ok(preview)) => preview,
        };
        let mut lines = vec![if preview.strictest_posture {
            "Data posture: strictest available. Requests carry every control the provider offers."
                .to_string()
        } else {
            "Data posture: provider default. Requests carry no data-control fields.".to_string()
        }];
        if !preview.route_resolved {
            lines.push(
                burin_tui_util::localization::translate(
                    "Selected model: not in the catalog, so its data handling is unknown.",
                )
                .to_string(),
            );
            return lines;
        }
        lines.push(
            match preview.training_default.as_deref() {
                Some("trains") => burin_tui_util::localization::translate(
                    "Selected model: the provider trains on API traffic.",
                ),
                Some("does_not_train") => burin_tui_util::localization::translate(
                    "Selected model: the provider does not train on API traffic.",
                ),
                Some(_) => burin_tui_util::localization::translate(
                    "Selected model: the provider does not say whether it trains on API traffic.",
                ),
                None => burin_tui_util::localization::translate(
                    "Selected model: its data handling has not been researched.",
                ),
            }
            .to_string(),
        );
        if let Some(note) = &preview.note {
            lines.push(note.clone());
        }
        if preview.refused_by_posture {
            lines.push(
                burin_tui_util::localization::translate("This posture refuses the selected model: it trains on API traffic and offers no control to stop it.")
                    .to_string(),
            );
        }
        lines
    }

    // ---- row builders ----------------------------------------------------

    fn privacy_rows(&self) -> Vec<SettingsRowView> {
        if self.privacy_invalid {
            return vec![enum_row(
                SettingsFieldId::InferenceDestination,
                burin_tui_util::localization::translate("Where AI runs"),
                "Unreadable profile; model requests blocked".to_string(),
            )];
        }
        let profile = self.privacy.clone().unwrap_or_default();
        let mut rows = vec![enum_row(
            SettingsFieldId::InferenceDestination,
            burin_tui_util::localization::translate("Where AI runs"),
            profile.inference_reach.label().to_string(),
        )];
        // Choose the destination before offering the independent training
        // option. A missing profile is local-only, not a saved choice.
        if self.privacy.is_some() {
            rows.push(bool_row(
                SettingsFieldId::TrainingDiscounts,
                burin_tui_util::localization::translate("Allow training discounts"),
                profile.allow_training_discounts,
            ));
        }
        rows
    }

    fn notification_rows(&self) -> Vec<SettingsRowView> {
        let n = &self.notifications;
        vec![
            bool_row(
                SettingsFieldId::NotifEnabled,
                burin_tui_util::localization::translate("Enable notifications"),
                n.enabled,
            ),
            bool_row(
                SettingsFieldId::NotifTurnComplete,
                burin_tui_util::localization::translate("On turn complete"),
                n.events.turn_complete,
            ),
            bool_row(
                SettingsFieldId::NotifNeedsInput,
                burin_tui_util::localization::translate("On needs input"),
                n.events.needs_input,
            ),
            bool_row(
                SettingsFieldId::NotifFailed,
                burin_tui_util::localization::translate("On failed"),
                n.events.failed,
            ),
            bool_row(
                SettingsFieldId::NotifDesktop,
                burin_tui_util::localization::translate("Desktop toast"),
                n.channels.desktop,
            ),
            bool_row(
                SettingsFieldId::NotifSound,
                burin_tui_util::localization::translate("Sound"),
                n.channels.sound,
            ),
            bool_row(
                SettingsFieldId::NotifBell,
                burin_tui_util::localization::translate("Terminal bell"),
                n.channels.bell,
            ),
            bool_row(
                SettingsFieldId::NotifOnlyUnfocused,
                burin_tui_util::localization::translate("Only when unfocused"),
                n.only_when_unfocused,
            ),
            number_row(
                SettingsFieldId::NotifMinTurnSeconds,
                burin_tui_util::localization::translate("Min turn seconds"),
                n.min_turn_seconds.to_string(),
            ),
            bool_row(
                SettingsFieldId::NotifSummaryEnabled,
                burin_tui_util::localization::translate("LLM summary"),
                n.summary.enabled,
            ),
            text_row(
                SettingsFieldId::NotifSummaryModel,
                burin_tui_util::localization::translate("Summary model"),
                n.summary.model.clone(),
            ),
        ]
    }

    fn agent_rows(&self) -> Vec<SettingsRowView> {
        let r = &self.runtime;
        vec![
            enum_row(
                SettingsFieldId::Mode,
                burin_tui_util::localization::translate("Mode"),
                r.mode.clone(),
            ),
            action_row(
                SettingsFieldId::Model,
                "Model / provider",
                r.model_label.clone(),
            ),
            // The saved rung, not the runtime mirror: this row edits and
            // persists `tui.session.approvalRung`, and showing the live value
            // while writing the saved one is how a row lies about what it did.
            enum_row(
                SettingsFieldId::Approval,
                burin_tui_util::localization::translate("Approval"),
                approval_rung_label(self.session.approval_rung.as_ref()),
            ),
            action_row(
                SettingsFieldId::ApplyMode,
                "Apply mode",
                r.apply_mode.clone(),
            ),
            action_row(
                SettingsFieldId::SpendLimit,
                "Spend limit",
                r.spend_limit.clone(),
            ),
        ]
    }

    fn appearance_rows(&self) -> Vec<SettingsRowView> {
        let r = &self.runtime;
        vec![
            enum_row(
                SettingsFieldId::Theme,
                burin_tui_util::localization::translate("Theme"),
                r.theme.clone(),
            ),
            enum_row(
                SettingsFieldId::Accessibility,
                burin_tui_util::localization::translate("Accessibility"),
                r.accessibility.clone(),
            ),
            enum_row(
                SettingsFieldId::Density,
                burin_tui_util::localization::translate("Transcript density"),
                r.density.label().to_string(),
            ),
            enum_row(
                SettingsFieldId::StatusLine,
                burin_tui_util::localization::translate("Status line"),
                r.status_line_detail.label().to_string(),
            ),
            bool_row(
                SettingsFieldId::Debug,
                burin_tui_util::localization::translate("Debug surface"),
                r.debug,
            ),
        ]
    }

    fn guard_rows(&self) -> Vec<SettingsRowView> {
        vec![
            enum_row(
                SettingsFieldId::SecurityMode,
                burin_tui_util::localization::translate("Security mode"),
                optional_label(self.session.security_mode.as_deref(), "runtime default"),
            ),
            text_row(
                SettingsFieldId::GuardModel,
                burin_tui_util::localization::translate("Guard model"),
                self.session
                    .guard_model
                    .clone()
                    .unwrap_or_else(|| "default".to_string()),
            ),
        ]
    }

    fn session_rows(&self) -> Vec<SettingsRowView> {
        vec![
            enum_row(
                SettingsFieldId::Language,
                burin_tui_util::localization::translate("Conversation language"),
                language_label(self.session.conversation_language.as_deref()),
            ),
            bool_row(
                SettingsFieldId::GitCheckpoint,
                burin_tui_util::localization::translate("Git checkpoint"),
                self.session.git_checkpoint_enabled(),
            ),
            enum_row(
                SettingsFieldId::MidTurnDelivery,
                burin_tui_util::localization::translate("Message sent mid-turn"),
                mid_turn_delivery_label(self.session.mid_turn_delivery()),
            ),
            enum_row(
                SettingsFieldId::SandboxProfile,
                burin_tui_util::localization::translate("Process sandbox"),
                sandbox_profile_label(self.session.sandbox_profile.as_ref()),
            ),
            action_row(
                SettingsFieldId::ProjectPermissions,
                burin_tui_util::localization::translate("Project permissions"),
                "Review or remove".to_string(),
            ),
            action_row(
                SettingsFieldId::WorkspaceTrust,
                burin_tui_util::localization::translate("Workspace trust"),
                "Review or change".to_string(),
            ),
            enum_row(
                SettingsFieldId::SessionNameMode,
                burin_tui_util::localization::translate("Session names"),
                session_name_mode_label(self.session_titles.mode).to_string(),
            ),
            text_row(
                SettingsFieldId::SessionNameModel,
                burin_tui_util::localization::translate("Session name model"),
                self.session_titles.model.clone(),
            ),
        ]
    }
}

// ---- row constructors ----------------------------------------------------

fn bool_row(id: SettingsFieldId, label: &'static str, value: bool) -> SettingsRowView {
    SettingsRowView {
        id,
        label,
        value: if value {
            "[x] on".to_string()
        } else {
            "[ ] off".to_string()
        },
        kind: SettingsKind::Bool,
    }
}

fn enum_row(id: SettingsFieldId, label: &'static str, value: String) -> SettingsRowView {
    SettingsRowView {
        id,
        label,
        value,
        kind: SettingsKind::Enum,
    }
}

fn number_row(id: SettingsFieldId, label: &'static str, value: String) -> SettingsRowView {
    SettingsRowView {
        id,
        label,
        value,
        kind: SettingsKind::Number,
    }
}

fn text_row(id: SettingsFieldId, label: &'static str, value: String) -> SettingsRowView {
    SettingsRowView {
        id,
        label,
        value,
        kind: SettingsKind::Text,
    }
}

fn action_row(id: SettingsFieldId, label: &'static str, value: String) -> SettingsRowView {
    SettingsRowView {
        id,
        label,
        value,
        kind: SettingsKind::Action,
    }
}

// ---- value helpers -------------------------------------------------------

fn optional_label(value: Option<&str>, default_label: &str) -> String {
    match value {
        Some(raw) if !raw.trim().is_empty() => raw.to_string(),
        _ => default_label.to_string(),
    }
}

/// Say what the mode does, not what it is called: the row has to answer "what
/// happens if I type while it is working?" without the reader knowing the
/// vocabulary.
fn mid_turn_delivery_label((delivery, unrecognized): (MidTurnDelivery, Option<String>)) -> String {
    let label = match delivery {
        MidTurnDelivery::Steer => burin_tui_util::localization::translate("steer this turn"),
        MidTurnDelivery::Interrupt => burin_tui_util::localization::translate("interrupt now"),
        MidTurnDelivery::Queue => burin_tui_util::localization::translate("queue for next turn"),
    };
    // Naming the rejected value in the row itself means the pane that shows the
    // setting is also the pane that shows it is not the setting on file.
    match unrecognized {
        Some(bad) => burin_tui_util::localized_format!(
            "{label} (config says {bad:?}, which is not a mode)",
            bad = bad,
            label = label
        ),
        None => label.to_string(),
    }
}

/// Step the delivery-mode cycle. An unrecognized configured value is not on the
/// cycle, so it lands on the unset slot: touching the row repairs the config
/// rather than silently keeping the bad value beside a working default.
fn cycle_mid_turn_delivery(
    current: Option<&MidTurnDeliverySetting>,
    delta: i32,
) -> Option<MidTurnDeliverySetting> {
    let current = match current {
        Some(MidTurnDeliverySetting::Known(mode)) => Some(*mode),
        Some(MidTurnDeliverySetting::Unknown(_)) | None => None,
    };
    let index = MID_TURN_DELIVERY_CYCLE
        .iter()
        .position(|value| *value == current)
        .unwrap_or(0) as i32;
    let len = MID_TURN_DELIVERY_CYCLE.len() as i32;
    let next = ((index + delta) % len + len) % len;
    MID_TURN_DELIVERY_CYCLE[next as usize].map(MidTurnDeliverySetting::Known)
}

fn language_label(code: Option<&str>) -> String {
    match code {
        Some(code) if !code.trim().is_empty() => code.to_string(),
        _ => burin_tui_util::localization::translate("default English").to_string(),
    }
}

/// What the Settings row shows for the persisted profile.
///
/// The valid-value arm keys on `SandboxProfileChoice::parse`, so a profile the
/// registry defines renders as itself instead of as "invalid". Spelling the
/// accepted names out here was the other half of bc#8381: `review` parsed,
/// resolved, and rendered as an invalid string.
/// The Approval row's value: the saved rung's name and what it does.
///
/// Absent means the interactive default, and the row says so rather than
/// showing a blank: "no value" and "the default rung" are the same file state
/// but not the same thing to read.
fn approval_rung_label(configured: Option<&serde_json::Value>) -> String {
    let name = configured.and_then(serde_json::Value::as_str);
    match name {
        None => burin_tui_util::localized_format!("{} (default)", default_interactive_rung().name),
        Some(name) => match approval_rung_by_name(name) {
            Some(rung) => format!("{} — {}", rung.name, rung.summary),
            // A hand-edited value that is not a rung. Naming it beats showing
            // the default the session actually fell back to, which would read
            // as the file having been accepted.
            None => burin_tui_util::localized_format!(
                "invalid approval rung (choose {})",
                approval_rung_names().join(", ")
            ),
        },
    }
}

fn sandbox_profile_label(profile: Option<&SandboxProfileSetting>) -> String {
    match profile {
        Some(SandboxProfileSetting::Text(value)) => match SandboxProfileChoice::parse(value) {
            // Distinct from the unset arm below on purpose. Both enforce the
            // same confinement, but an explicit value also SUPPRESSES a mode's
            // own default: `resolve_sandbox_profile_for_mode` consults user
            // config before the mapping's `mode_default`, so a pinned
            // `worktree` is how review mode stops resolving to `review`. Two
            // adjacent cycle positions that rendered identically would read as
            // a row that does not respond.
            Some(SandboxProfileChoice::Worktree) => burin_tui_util::localization::translate(
                "worktree (pinned; overrides a mode's own default)",
            )
            .to_string(),
            Some(SandboxProfileChoice::Review) => burin_tui_util::localization::translate(
                "review (workspace paths, project verifiers allowed)",
            )
            .to_string(),
            Some(SandboxProfileChoice::Unrestricted) => {
                burin_tui_util::localization::translate("unrestricted (full operator authority)")
                    .to_string()
            }
            None => burin_tui_util::localized_format!(
                "invalid sandbox profile string (choose {})",
                spellable_sandbox_profiles()
            ),
        },
        Some(setting @ SandboxProfileSetting::Unknown(_)) => {
            burin_tui_util::localized_format!(
                "invalid sandbox profile {} (choose {})",
                setting.value_kind(),
                spellable_sandbox_profiles()
            )
        }
        None => burin_tui_util::localization::translate("worktree (confined default)").to_string(),
    }
}

/// Step a `u64` by `delta * step`, clamped to `[min, max]`.
fn step_u64(current: u64, delta: i32, step: u64, min: u64, max: u64) -> u64 {
    let signed = current as i128 + i128::from(delta) * step as i128;
    signed.clamp(min as i128, max as i128) as u64
}

/// Cycle an `Option<String>` config value through `cycle` (where `""` maps to
/// `None`) by a signed delta.
/// The user-facing label for a session-naming mode.
///
/// Plain product vocabulary: it says what the user gets, not which model or
/// pipeline produces it. Keep these in step with the IDE's settings copy.
fn session_name_mode_label(mode: SessionTitleMode) -> &'static str {
    match mode {
        SessionTitleMode::Smart => {
            burin_tui_util::localization::translate("Name sessions from the work")
        }
        SessionTitleMode::Instant => {
            burin_tui_util::localization::translate("Name sessions on this device")
        }
        SessionTitleMode::Off => burin_tui_util::localization::translate("Use my first line"),
    }
}

/// Step through the naming modes in a stable order.
fn cycle_session_name_mode(current: SessionTitleMode, delta: i32) -> SessionTitleMode {
    const ORDER: [SessionTitleMode; 3] = [
        SessionTitleMode::Smart,
        SessionTitleMode::Instant,
        SessionTitleMode::Off,
    ];
    let index = ORDER
        .iter()
        .position(|mode| *mode == current)
        .unwrap_or_default();
    let len = ORDER.len() as i32;
    let next = (index as i32 + delta).rem_euclid(len);
    ORDER[next as usize]
}

fn cycle_optional(current: Option<&str>, cycle: &[&str], delta: i32) -> Option<String> {
    let current_value = current.unwrap_or("");
    let index = cycle
        .iter()
        .position(|value| *value == current_value)
        .unwrap_or(0) as i32;
    let len = cycle.len() as i32;
    let next = ((index + delta) % len + len) % len;
    let value = cycle[next as usize];
    if value.is_empty() {
        None
    } else {
        Some(value.to_string())
    }
}

#[cfg(test)]
#[path = "settings_tests.rs"]
mod tests;
