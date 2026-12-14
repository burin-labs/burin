use burin_tui_permissions::permission_policy::standing_approval_rung;
use burin_tui_render::AccessibilityMode;
use burin_tui_state::{AgentMode, Overlay, StatusLineDetail, TranscriptDensity};
use burin_tui_util::{notification_config, session_config, session_title_config};

use crate::core::app::App;
use crate::core::settings_config;
use crate::core::{SettingsFieldId, SettingsSurface};

/// Adjust the focused Settings row. Config-backed fields are mutated in the
/// pane and persisted; runtime fields route to the app's own setters.
pub(super) fn apply_settings_adjust(app: &mut App, delta: i32) {
    if app.pending_privacy_edit.is_some() {
        app.set_ui_notice_sticky(Some(
            "Privacy reconfiguration is waiting for the previous runtime to stop. Use /restart-harn to retry.".to_string(),
        ));
        return;
    }
    let Some(id) = app.overlay_data.settings.focused_id() else {
        return;
    };
    if id.surface() == SettingsSurface::Runtime {
        apply_settings_runtime_adjust(app, id, delta);
        return;
    }
    if let Some(surface) = app.overlay_data.settings.adjust(delta) {
        debug_assert_eq!(surface, id.surface());
        persist_settings_field(app, id);
    }
}

/// Flip the focused Settings boolean row (Space/Enter). Routes through the same
/// adjust path so runtime bools (Verbose/Debug) hit the app's setters and
/// config bools persist to disk. A no-op on non-boolean rows.
pub(super) fn apply_settings_toggle(app: &mut App) {
    let Some(currently_on) = app.overlay_data.settings.focused_bool() else {
        return;
    };
    let delta = if currently_on { -1 } else { 1 };
    apply_settings_adjust(app, delta);
}

/// Activate the focused Settings row (Enter): begin editing a text field,
/// deep-link an action row, else adjust forward.
pub(super) fn apply_settings_activate(app: &mut App) {
    let Some(id) = app.overlay_data.settings.focused_id() else {
        return;
    };
    if id.is_text() {
        app.overlay_data.settings.begin_edit();
        return;
    }
    match id {
        SettingsFieldId::Model => {
            // Launch the model picker as a *sub*-overlay of Settings: confirm or
            // cancel returns here instead of closing to the transcript.
            app.overlay_return = Some(Overlay::Settings);
            app.open_overlay(Overlay::ModelPicker);
        }
        SettingsFieldId::ApplyMode => app.set_ui_notice(Some(
            "Use /apply-mode <live|staged> to change the filesystem apply mode.".to_string(),
        )),
        SettingsFieldId::SpendLimit => app.set_ui_notice(Some(
            "Use /limit [$amount|Ntok|off] to set the default per-session spend cap.".to_string(),
        )),
        SettingsFieldId::ProjectPermissions => {
            app.close_overlay();
            match app.open_project_permissions() {
                Ok(Some(notice)) | Err(notice) => app.set_ui_notice_sticky(Some(notice)),
                Ok(None) => {}
            }
        }
        SettingsFieldId::WorkspaceTrust => {
            app.close_overlay();
            if app.turn_in_flight() || app.approval.is_some() {
                app.set_ui_notice_sticky(Some(
                    "Finish the current activity before changing workspace trust.".into(),
                ));
            } else {
                app.approval = Some(crate::core::app::PendingApproval {
                    request: burin_tui_render::workspace_trust_request(&app.project_root),
                    state: burin_tui_render::ApprovalState::with_selected(
                        burin_tui_render::WORKSPACE_TRUST_DEFAULT_OPTION,
                    ),
                    wire_id: serde_json::Value::Null,
                    reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
                    program_reply: None,
                    grants_workspace_trust: false,
                    session_command: None,
                    tool_call_id: None,
                });
            }
        }
        _ => apply_settings_adjust(app, 1),
    }
}

/// Save a privacy choice the only way the immutable inference floor allows:
/// retire the running runtime, save, and start a new one. `/settings` and the
/// first-run setup card both come here, so there is one path for the change.
pub(in crate::core) fn request_privacy_edit(
    app: &mut App,
    edit: burin_tui_util::privacy_profile::PrivacyProfileEdit,
) {
    if !app.restart_harn_supported || app.session_id.is_none() {
        app.set_ui_notice_sticky(Some(
            "Privacy changes require an owned runtime and an active session.".to_string(),
        ));
        return;
    }
    app.pending_privacy_edit = Some(edit);
    app.discard_queued_prompts();
    super::cancel_pending_checkpoint_submission(app);
    app.discard_deferred_conversation_command();
    app.ignore_late_turn_frames = true;
    app.restart_harn_requested = true;
    app.set_ui_notice_sticky(Some("Applying your privacy choice.".to_string()));
}

/// Persist one edited Settings leaf back to `~/.burin/config.json`, keeping the
/// live in-process copies + env in sync. Merging only the edited leaf prevents
/// a stale overlay snapshot from replacing disjoint concurrent edits.
pub(super) fn persist_settings_field(app: &mut App, id: SettingsFieldId) {
    match id.surface() {
        SettingsSurface::Privacy => {
            let desired = app
                .overlay_data
                .settings
                .privacy
                .clone()
                .unwrap_or_default();
            // Restore the effective snapshot until the owner confirms shutdown
            // and restarts with the newly saved immutable host floor.
            app.overlay_data
                .settings
                .set_privacy(settings_config::load_privacy(
                    app.settings_config_path.as_deref(),
                ));
            use burin_tui_util::privacy_profile::PrivacyProfileEdit;
            request_privacy_edit(
                app,
                match id {
                    SettingsFieldId::InferenceDestination => {
                        PrivacyProfileEdit::Destination(desired.inference_reach)
                    }
                    SettingsFieldId::TrainingDiscounts => {
                        PrivacyProfileEdit::TrainingDiscounts(desired.allow_training_discounts)
                    }
                    _ => unreachable!("privacy surface has only privacy fields"),
                },
            );
        }
        SettingsSurface::Notifications => {
            let desired = app.overlay_data.settings.notifications.clone();
            match settings_config::update_notification(
                app.settings_config_path.as_deref(),
                |current| {
                    merge_notification_field(id, &desired, current);
                },
            ) {
                Ok(mutation) => {
                    app.notification_config = mutation.config.clone();
                    app.overlay_data.settings.notifications = mutation.config;
                }
                Err(error) => {
                    let persisted =
                        settings_config::load_notification(app.settings_config_path.as_deref());
                    app.notification_config = persisted.clone();
                    app.overlay_data.settings.notifications = persisted;
                    app.set_ui_notice_sticky(Some(format!(
                        "Could not save notification config: {error}."
                    )));
                }
            }
        }
        SettingsSurface::SessionTitles => {
            let desired = app.overlay_data.settings.session_titles.clone();
            match settings_config::update_session_titles(
                app.settings_config_path.as_deref(),
                |current| {
                    merge_session_title_field(id, &desired, current);
                },
            ) {
                Ok(mutation) => {
                    app.overlay_data.settings.session_titles = mutation.config;
                }
                Err(error) => {
                    let persisted =
                        settings_config::load_session_titles(app.settings_config_path.as_deref());
                    app.overlay_data.settings.session_titles = persisted;
                    app.set_ui_notice_sticky(Some(format!(
                        "Could not save session name settings: {error}."
                    )));
                }
            }
        }
        SettingsSurface::Session => {
            let desired = app.overlay_data.settings.session.clone();
            match settings_config::update_session(app.settings_config_path.as_deref(), |current| {
                merge_session_field(id, &desired, current)
            }) {
                Ok(mutation) => {
                    app.host_session_controls
                        .set_user_language(mutation.config.language());
                    // The approval rung is the one session setting that also
                    // governs the RUNNING session, so the saved value is
                    // published to the app and host controls here rather than
                    // taking effect at the next launch. Read back out of the
                    // mutation, not out of the pane, so what the session runs
                    // is what the file now holds (bc#8752).
                    if id == SettingsFieldId::Approval {
                        let (rung, _) =
                            standing_approval_rung(mutation.config.standing_approval_rung_text());
                        app.set_approval_rung(rung);
                    }
                    app.overlay_data.settings.session = mutation.config;
                }
                Err(error) => {
                    let persisted =
                        settings_config::load_session(app.settings_config_path.as_deref());
                    app.host_session_controls
                        .set_user_language(persisted.language());
                    app.overlay_data.settings.session = persisted;
                    app.set_ui_notice_sticky(Some(format!(
                        "Could not save session config: {error}."
                    )));
                }
            }
        }
        SettingsSurface::Runtime => {}
    }
}

/// Apply a runtime Settings edit through the app's typed setters, then refresh
/// the pane's runtime mirror so the row reflects the new value.
fn apply_settings_runtime_adjust(app: &mut App, id: SettingsFieldId, delta: i32) {
    match id {
        SettingsFieldId::Mode => {
            let order = [
                AgentMode::Agent,
                AgentMode::Plan,
                AgentMode::Ask,
                AgentMode::Architect,
            ];
            app.runtime
                .set_mode(cycle_value(&order, app.runtime.mode(), delta));
        }
        SettingsFieldId::Theme => {
            let order = ["auto", "dark", "light"];
            let current = order
                .iter()
                .position(|value| *value == app.theme)
                .unwrap_or(0);
            app.theme = cycle_index(&order, current, delta).to_string();
        }
        SettingsFieldId::Accessibility => {
            let order = [
                AccessibilityMode::Auto,
                AccessibilityMode::On,
                AccessibilityMode::Off,
            ];
            let next = cycle_value(&order, app.accessibility_mode, delta);
            if let Err(error) = crate::core::commit_accessibility_mode(app, next) {
                app.set_ui_notice_sticky(Some(format!(
                    "Could not save accessibility config: {error}."
                )));
            }
        }
        SettingsFieldId::Verbose => app.ui.set_verbose_tool_calls(delta > 0),
        SettingsFieldId::Density => {
            // Left/right walks the scale in the direction pressed rather than
            // cycling, so the row behaves like every other enum row here.
            let next = adjacent_in(&TranscriptDensity::ALL, app.ui.density(), delta);
            app.ui.set_density(next);
            persist_preference(app, "Transcript density", next);
        }
        SettingsFieldId::StatusLine => {
            let next = adjacent_in(&StatusLineDetail::ALL, app.ui.status_line_detail(), delta);
            app.ui.set_status_line_detail(next);
            persist_preference(app, "Status line", next);
        }
        SettingsFieldId::Debug => app.ui.set_debug_enabled(delta > 0),
        // Model / ApplyMode / SpendLimit are action rows (Enter deep-links).
        _ => {}
    }
    app.seed_settings_runtime();
}

/// Merge one edited session-name leaf onto the freshly-read config.
///
/// Only the edited leaf is copied across, so a stale overlay snapshot cannot
/// overwrite a disjoint concurrent edit made in another surface.
fn merge_session_title_field(
    id: SettingsFieldId,
    desired: &session_title_config::SessionTitleConfig,
    current: &mut session_title_config::SessionTitleConfig,
) {
    match id {
        SettingsFieldId::SessionNameMode => current.mode = desired.mode,
        SettingsFieldId::SessionNameModel => current.model.clone_from(&desired.model),
        _ => {}
    }
}

fn merge_notification_field(
    id: SettingsFieldId,
    desired: &notification_config::NotificationConfig,
    current: &mut notification_config::NotificationConfig,
) {
    match id {
        SettingsFieldId::NotifEnabled => current.enabled = desired.enabled,
        SettingsFieldId::NotifTurnComplete => {
            current.events.turn_complete = desired.events.turn_complete;
        }
        SettingsFieldId::NotifNeedsInput => {
            current.events.needs_input = desired.events.needs_input;
        }
        SettingsFieldId::NotifFailed => current.events.failed = desired.events.failed,
        SettingsFieldId::NotifDesktop => current.channels.desktop = desired.channels.desktop,
        SettingsFieldId::NotifSound => current.channels.sound = desired.channels.sound,
        SettingsFieldId::NotifBell => current.channels.bell = desired.channels.bell,
        SettingsFieldId::NotifOnlyUnfocused => {
            current.only_when_unfocused = desired.only_when_unfocused;
        }
        SettingsFieldId::NotifMinTurnSeconds => {
            current.min_turn_seconds = desired.min_turn_seconds;
        }
        SettingsFieldId::NotifSummaryEnabled => {
            current.summary.enabled = desired.summary.enabled;
        }
        SettingsFieldId::NotifSummaryModel => {
            current.summary.model.clone_from(&desired.summary.model);
        }
        _ => debug_assert!(false, "non-notification field passed to notification merge"),
    }
}

fn merge_session_field(
    id: SettingsFieldId,
    desired: &session_config::SessionConfig,
    current: &mut session_config::SessionConfig,
) {
    match id {
        SettingsFieldId::SecurityMode => current.security_mode.clone_from(&desired.security_mode),
        SettingsFieldId::GuardModel => current.guard_model.clone_from(&desired.guard_model),
        SettingsFieldId::Language => current
            .conversation_language
            .clone_from(&desired.conversation_language),
        SettingsFieldId::GitCheckpoint => current.git_checkpoint = desired.git_checkpoint,
        SettingsFieldId::MidTurnDelivery => {
            current
                .mid_turn_delivery
                .clone_from(&desired.mid_turn_delivery);
        }
        SettingsFieldId::SandboxProfile => {
            current.sandbox_profile.clone_from(&desired.sandbox_profile);
        }
        SettingsFieldId::Approval => {
            current.approval_rung.clone_from(&desired.approval_rung);
        }
        _ => debug_assert!(false, "non-session field passed to session merge"),
    }
}

/// Cycle a `Copy + PartialEq` value through a fixed ordered slice by a signed
/// delta (wrapping).
fn cycle_value<T: Copy + PartialEq>(order: &[T], current: T, delta: i32) -> T {
    let index = order
        .iter()
        .position(|value| *value == current)
        .unwrap_or(0);
    cycle_index(order, index, delta)
}

fn cycle_index<T: Copy>(order: &[T], index: usize, delta: i32) -> T {
    let len = order.len() as i32;
    let next = ((index as i32 + delta) % len + len) % len;
    order[next as usize]
}

/// The value one step from `current` along `all` in the direction of `delta`,
/// clamped at each end. Distinct from a wrapping `cycle`: a settings row that
/// jumped from the last value back to the first on a right-arrow would read
/// as a bug rather than as a cycle.
fn adjacent_in<T: Copy + PartialEq>(all: &[T], current: T, delta: i32) -> T {
    let index = all
        .iter()
        .position(|value| *value == current)
        .unwrap_or(all.len() / 2);
    let next = if delta > 0 {
        (index + 1).min(all.len() - 1)
    } else {
        index.saturating_sub(1)
    };
    all[next]
}

/// Remember a display preference in `~/.burin/config.json`. The in-session
/// change has already been applied; a failed write demotes it to this session
/// only and says so, rather than silently forgetting the choice at the next
/// launch.
fn persist_preference<T: burin_tui_util::tui_preference::TuiPreference>(
    app: &mut App,
    label: &str,
    value: T,
) {
    if let Err(error) = burin_tui_util::tui_preference::persist(value) {
        app.set_ui_notice_sticky(Some(format!(
            "{label} changed for this session only: {error}"
        )));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sandbox_profile_merge_updates_only_that_session_leaf() {
        let desired = session_config::SessionConfig {
            sandbox_profile: Some(session_config::SandboxProfileSetting::Text(
                "unrestricted".to_string(),
            )),
            ..session_config::SessionConfig::default()
        };
        let mut current = session_config::SessionConfig {
            guard_model: Some("keep-me".to_string()),
            ..session_config::SessionConfig::default()
        };

        merge_session_field(SettingsFieldId::SandboxProfile, &desired, &mut current);

        assert_eq!(
            current
                .sandbox_profile
                .as_ref()
                .and_then(session_config::SandboxProfileSetting::text),
            Some("unrestricted")
        );
        assert_eq!(current.guard_model.as_deref(), Some("keep-me"));
    }

    #[test]
    fn editing_a_sibling_field_preserves_an_invalid_sandbox_value() {
        let invalid = session_config::SandboxProfileSetting::Unknown(serde_json::json!({
            "unexpected": true
        }));
        let desired = session_config::SessionConfig {
            git_checkpoint: Some(true),
            ..session_config::SessionConfig::default()
        };
        let mut current = session_config::SessionConfig {
            sandbox_profile: Some(invalid.clone()),
            git_checkpoint: Some(false),
            ..session_config::SessionConfig::default()
        };

        merge_session_field(SettingsFieldId::GitCheckpoint, &desired, &mut current);

        assert_eq!(current.git_checkpoint, Some(true));
        assert_eq!(current.sandbox_profile, Some(invalid));
    }
}
