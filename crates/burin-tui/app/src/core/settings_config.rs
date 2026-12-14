use std::path::Path;

use burin_tui_util::config_file::ConfigFileError;
use burin_tui_util::{notification_config, privacy_profile, session_config, session_title_config};

pub(super) fn load_privacy(
    path: Option<&Path>,
) -> Result<Option<privacy_profile::PrivacyProfile>, privacy_profile::InvalidPrivacyProfile> {
    path.map_or_else(privacy_profile::load, privacy_profile::load_from_path)
}

pub(super) fn load_notification(path: Option<&Path>) -> notification_config::NotificationConfig {
    path.map_or_else(
        notification_config::load,
        notification_config::load_from_path,
    )
}

pub(super) fn update_notification(
    path: Option<&Path>,
    mutate: impl FnOnce(&mut notification_config::NotificationConfig),
) -> Result<notification_config::ConfigMutation, ConfigFileError> {
    match path {
        Some(path) => notification_config::update_at_path(path, mutate),
        None => notification_config::update(mutate),
    }
}

pub(super) fn load_session(path: Option<&Path>) -> session_config::SessionConfig {
    path.map_or_else(session_config::load, session_config::load_from_path)
}

pub(super) fn update_session(
    path: Option<&Path>,
    mutate: impl FnOnce(&mut session_config::SessionConfig),
) -> Result<session_config::ConfigMutation, ConfigFileError> {
    match path {
        Some(path) => session_config::update_at_path(path, mutate),
        None => session_config::update(mutate),
    }
}

pub(super) fn load_session_titles(path: Option<&Path>) -> session_title_config::SessionTitleConfig {
    path.map_or_else(
        session_title_config::load,
        session_title_config::load_from_path,
    )
}

pub(super) fn update_session_titles(
    path: Option<&Path>,
    mutate: impl FnOnce(&mut session_title_config::SessionTitleConfig),
) -> Result<session_title_config::ConfigMutation, ConfigFileError> {
    match path {
        Some(path) => session_title_config::update_at_path(path, mutate),
        None => session_title_config::update(mutate),
    }
}
