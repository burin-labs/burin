//! Host settings resolved once, before an [`App`](super::App) is built.
//!
//! ## Why this type exists (bc#7913)
//!
//! `App::new()` used to resolve host settings from the live process environment
//! and from files under `~/.burin` while the struct was being built: the
//! feature-flag map, the timeline store, the lane config, the transcript
//! density, the visible-turn window, the tool-result spool threshold, the
//! notification config, and the permission-policy / workspace-trust files
//! session approval re-reads on every `session/request_permission`.
//!
//! That made every test which constructs an `App` a participant in every other
//! test's environment mutation, whether or not it took the environment lock. A
//! lock only serializes the tests that take it. An unguarded READER reads
//! straight through a writer's window, and by the time it follows a path out
//! of that window the writer's temporary directory has already been destroyed.
//! The result was a parallel-only failure that named a victim and never named
//! a writer.
//!
//! The first cut (#7928) moved the seven UI/host settings onto this type and
//! left the policy-file resolver on the live environment. Slash-command tests
//! that write `BURIN_PERMISSION_POLICY_USER_PATH` then raced the unguarded
//! interactive-approval reader (bc#7913 residual). The same owner now
//! snapshots those paths too.
//!
//! The fix owns the reader rather than adding another guarded writer: the
//! values are resolved by whoever owns the process boundary and handed in. The
//! test path is given [`AppHostConfig::fixed`], which reads no environment
//! variable and opens no file, so there is nothing left to race against.
//! A test that genuinely wants host resolution asks for it by name with
//! [`AppHostConfig::resolve_from_host`] while holding the environment lock.

use burin_tui_permissions::permission_policy::PolicyFilePaths;
use burin_tui_state::{StatusLineDetail, TimelineStore, TranscriptDensity};
use burin_tui_util::lane_config::LaneConfig;
use burin_tui_util::notification_config::NotificationConfig;
use std::path::PathBuf;

use super::PURPOSE_LABELS_FLAG;

/// Every host-resolved setting [`App::new_with_host_config`] needs.
///
/// [`App::new_with_host_config`]: super::App::new_with_host_config
#[derive(Debug, Clone)]
pub struct AppHostConfig {
    pub signals: burin_tui_util::signals_config::SignalsConfig,
    /// Whether the purpose-labels feature flag is on for this host.
    pub purpose_labels_enabled: bool,
    /// The transcript timeline store.
    pub timeline: TimelineStore,
    /// The lane charter configuration.
    pub lane_config: LaneConfig,
    /// The persisted transcript display density.
    pub density: TranscriptDensity,
    /// The persisted status-line detail level.
    pub status_line_detail: StatusLineDetail,
    /// How many turns the transcript keeps visible.
    pub visible_turns: usize,
    /// Byte threshold past which a tool result is spooled rather than inlined.
    pub tool_result_spool_threshold_bytes: usize,
    /// Desktop/terminal notification settings.
    pub notification_config: NotificationConfig,
    /// Where a settings write goes, or `None` when settings are not persisted.
    pub settings_config_path: Option<PathBuf>,
    /// Permission-policy and workspace-trust files this session evaluates.
    pub policy_files: PolicyFilePaths,
}

impl AppHostConfig {
    /// Resolve every setting from the live environment and the user's
    /// `~/.burin` files. This is the production profile and the only one that
    /// touches ambient state.
    #[must_use]
    pub fn resolve_from_host() -> Self {
        Self {
            signals: burin_tui_util::signals_config::load(),
            purpose_labels_enabled: burin_tui_util::feature_flags::load()
                .is_enabled(PURPOSE_LABELS_FLAG),
            timeline: TimelineStore::from_env(),
            lane_config: burin_tui_util::lane_config::load(),
            density: burin_tui_util::tui_preference::load(None),
            status_line_detail: burin_tui_util::tui_preference::load(None),
            visible_turns: burin_tui_render::visible_turns_from_env(),
            tool_result_spool_threshold_bytes: super::tool_result_spool_threshold_bytes_from_env(),
            notification_config: burin_tui_util::notification_config::load(),
            settings_config_path: burin_tui_util::notification_config::config_path(),
            policy_files: PolicyFilePaths::from_host(),
        }
    }

    /// The fixed profile: defaults only, with no environment variable read and
    /// no file opened.
    ///
    /// This is what `App::new()` uses under `cfg(test)`. It is deliberately
    /// not `Default`, so that choosing it reads as a decision at the call site
    /// rather than as an omission.
    #[must_use]
    pub fn fixed() -> Self {
        Self {
            signals: burin_tui_util::signals_config::SignalsConfig::default(),
            purpose_labels_enabled: false,
            timeline: TimelineStore::new(),
            lane_config: LaneConfig::default(),
            density: TranscriptDensity::default(),
            status_line_detail: StatusLineDetail::default(),
            visible_turns: burin_tui_render::DEFAULT_VISIBLE_TURNS,
            tool_result_spool_threshold_bytes: super::DEFAULT_TOOL_RESULT_SPOOL_THRESHOLD_BYTES,
            notification_config: NotificationConfig::default(),
            settings_config_path: None,
            policy_files: PolicyFilePaths::isolated_empty(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_permissions::permission_policy::user_policy_path;

    #[test]
    fn fixed_does_not_snapshot_live_permission_policy_override() {
        let dir = tempfile::tempdir().expect("tempdir");
        let user = dir.path().join("user-permission-policy.json");
        let trust = dir.path().join("workspace-trust.json");
        std::fs::write(&user, "{}\n").expect("write user policy");
        let _env = burin_tui_util::test_env::permission_policy(&user, &trust);
        let config = AppHostConfig::fixed();
        assert_ne!(config.policy_files.user_policy, user_policy_path());
        assert_ne!(config.policy_files.user_policy, user);
    }

    #[test]
    fn resolve_from_host_snapshots_the_live_override() {
        let dir = tempfile::tempdir().expect("tempdir");
        let user = dir.path().join("user-permission-policy.json");
        let trust = dir.path().join("workspace-trust.json");
        std::fs::write(&user, "{}\n").expect("write user policy");
        let _env = burin_tui_util::test_env::permission_policy(&user, &trust);
        let config = AppHostConfig::resolve_from_host();
        assert_eq!(config.policy_files.user_policy, user_policy_path());
        assert_eq!(config.policy_files.workspace_trust, trust);
    }
}
