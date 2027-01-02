use burin_tui_engine::{
    approve_project_sandbox_review, review_project_sandbox_policy, revoke_project_sandbox_policy,
    EngineConfig, ProjectPolicyChanged, ProjectPolicyReview, ProjectPolicySource,
};
use burin_tui_render::{ApprovalOption, ApprovalRequest, ApprovalState};
use burin_tui_util::localization::translate;
use serde_json::Value;

use super::{App, ApprovalReplyKind, PendingApproval};

pub(crate) use burin_tui_render::approval::PROJECT_PERMISSIONS_REQUEST;
pub(crate) const ALLOW_PROJECT_PERMISSIONS: &str = "allow_project_permissions";
pub(crate) const REVOKE_PROJECT_PERMISSIONS: &str = "revoke_project_permissions";

#[derive(Default)]
pub(crate) struct ProjectPermissions {
    enabled: bool,
    review: Option<ProjectPolicyReview>,
    skipped: Option<String>,
    loopback_notice: Option<String>,
    approved: bool,
}

impl App {
    /// Only an interactive session running commands on this host may offer this.
    pub fn enable_project_permissions(&mut self) {
        self.project_permissions.enabled = true;
        self.refresh_project_permissions();
    }

    pub fn refresh_project_permissions(&mut self) {
        if !self.project_permissions.enabled {
            return;
        }
        // The snapshot must remain the one described by the mounted card.
        if self
            .approval
            .as_ref()
            .is_some_and(|pending| pending.request.request_id == PROJECT_PERMISSIONS_REQUEST)
        {
            return;
        }
        self.project_permissions.review = None;
        match EngineConfig::sandbox_setup_for_project(self.project_root.as_ref()) {
            Ok(setup) => {
                if setup.loopback_notice != self.project_permissions.loopback_notice {
                    if let Some(notice) = setup.loopback_notice.as_ref() {
                        self.record_startup_diagnostics([notice.clone()]);
                        self.timeline.push_notice(translate("Local networking is unavailable in this sandbox. Commands that need it may fail. See /sandbox for details."));
                    }
                    self.project_permissions.loopback_notice = setup.loopback_notice;
                }
                if setup.project_policy.source == ProjectPolicySource::Unapproved {
                    match setup.project_policy.review(self.project_root.as_ref()) {
                        Ok(review) if review.has_permissions() => {
                            self.project_permissions.review = Some(review);
                        }
                        Ok(_) => {}
                        Err(_) => self.set_ui_notice_sticky(Some(
                            translate("Could not review .burin/sandbox.json. Project commands continue without its extra permissions.").into(),
                        )),
                    }
                }
            }
            Err(_) => self.set_ui_notice_sticky(Some(
                translate("Could not read command permissions. Check your permissions settings before running commands.").into(),
            )),
        }
    }

    pub(crate) fn offer_project_permissions(&mut self) -> bool {
        if !self.project_permissions.enabled
            || self.should_quit
            || self.card_must_wait()
            || self.ui.overlay().is_open()
            || self.restart_harn_requested
            || self.turn_in_flight()
            || burin_tui_permissions::workspace_is_untrusted_read_only(&self.project_root)
        {
            return false;
        }
        let Some(review) = self.project_permissions.review.as_ref() else {
            return false;
        };
        if !review.is_for_project(self.project_root.as_ref())
            || self.project_permissions.skipped.as_deref() == Some(review.sha256())
        {
            return false;
        }
        self.project_permissions.approved = false;
        self.mount_project_permissions();
        true
    }

    /// Reopen the current project's permission decision, including a previous
    /// approval, so a person can inspect or withdraw it in the TUI.
    pub fn open_project_permissions(&mut self) -> Result<Option<String>, String> {
        if !self.project_permissions.enabled
            || !self.restart_harn_supported
            || self.session_id.is_none()
        {
            return Err(translate("Project permissions are available in a local session.").into());
        }
        if self.turn_in_flight() || self.approval.is_some() {
            return Err(translate(
                "Finish the current activity before changing project permissions.",
            )
            .into());
        }
        if burin_tui_permissions::workspace_is_untrusted_read_only(&self.project_root) {
            return Err(translate(
                "Trust this folder with /trust before changing project permissions.",
            )
            .into());
        }
        let setup = EngineConfig::sandbox_setup_for_project(self.project_root.as_ref()).map_err(
            |error| {
                burin_tui_util::localized_format!("Could not read project permissions: {}", error)
            },
        )?;
        match setup.project_policy.source {
            ProjectPolicySource::Absent => {
                return Ok(Some(
                    translate("This project has not requested extra permissions.").into(),
                ))
            }
            ProjectPolicySource::Launcher => {
                return Ok(Some(
                    translate(
                        "Project permissions are controlled by the launcher for this session.",
                    )
                    .into(),
                ))
            }
            ProjectPolicySource::Approved | ProjectPolicySource::Unapproved => {}
        }
        let review =
            review_project_sandbox_policy(self.project_root.as_ref()).map_err(|error| {
                burin_tui_util::localized_format!("Could not review project permissions: {}", error)
            })?;
        if !review.has_permissions() {
            return Ok(Some(
                translate("This project has not requested extra permissions.").into(),
            ));
        }
        self.project_permissions.approved =
            setup.project_policy.source == ProjectPolicySource::Approved;
        self.project_permissions.review = Some(review);
        self.project_permissions.loopback_notice = setup.loopback_notice;
        self.project_permissions.skipped = None;
        self.mount_project_permissions();
        Ok(None)
    }

    fn mount_project_permissions(&mut self) {
        let Some(review) = self.project_permissions.review.as_ref() else {
            return;
        };
        let approved = self.project_permissions.approved;
        let mut details = Vec::new();
        for path in review.requested_write_roots() {
            let shown = burin_tui_util::paths::home_dir()
                .and_then(|home| {
                    path.strip_prefix(home)
                        .ok()
                        .map(|rest| format!("~/{}", rest.display()))
                })
                .unwrap_or_else(|| path.display().to_string());
            details.push(burin_tui_util::localized_format!(
                "• Write files in {}",
                shown
            ));
        }
        for host in review.network_allow() {
            details.push(burin_tui_util::localized_format!(
                "• Connect to {} (Mac agent commands)",
                host
            ));
        }
        if review.allow_tcp_loopback() {
            details.push(if self.project_permissions.loopback_notice.is_some() {
                translate("• Use local networking (currently unavailable)").into()
            } else {
                translate("• Use local networking inside the sandbox, if available").into()
            });
        }
        self.approval = Some(PendingApproval {
            request: ApprovalRequest {
                request_id: PROJECT_PERMISSIONS_REQUEST.into(),
                tool_name: if approved { translate("This project has extra permissions") } else { translate("This project asks for extra permissions") }.into(),
                action_summary: String::new(),
                detail: Some(details.join("\n")),
                options: if approved { vec![
                    ApprovalOption::approve("keep_project_permissions", translate("Keep these permissions")),
                    ApprovalOption::deny(REVOKE_PROJECT_PERMISSIONS, translate("Remove these permissions")),
                ] } else { vec![
                    ApprovalOption::deny(
                        "skip_project_permissions",
                        translate("Continue without extra permissions"),
                    ),
                    ApprovalOption::approve(
                        ALLOW_PROJECT_PERMISSIONS,
                        translate("Allow these permissions"),
                    ),
                ] },
                diff_preview: None,
                execution_context: Vec::new(),
                locations: Vec::new(),
                tool_description: Some(burin_tui_util::localized_format!(
                    "This approval applies to this exact .burin/sandbox.json file, including when another folder uses the same file. Changes to the file need another review. On Linux, local networking is isolated from services already running on this computer.{}",
                    self.project_permissions.loopback_notice.as_ref().map(|notice| format!("\n\n{notice}")).unwrap_or_default()
                )),
                tool_schema_changed: false,
                risk_reason: None,
                person_only: false,
                workspace_trust_note: None,
            },
            state: ApprovalState::with_selected(0),
            wire_id: Value::Null,
            reply_kind: ApprovalReplyKind::AcpPermission,
            program_reply: None,
            grants_workspace_trust: false,
            session_command: None,
            tool_call_id: None,
        });
    }

    pub(crate) fn answer_project_permissions(&mut self, choice: &str) {
        let Some(review) = self.project_permissions.review.take() else {
            return;
        };
        if choice != ALLOW_PROJECT_PERMISSIONS && choice != REVOKE_PROJECT_PERMISSIONS {
            self.project_permissions.skipped = Some(review.sha256().to_string());
            self.set_ui_notice(Some(
                if self.project_permissions.approved {
                    translate("Project permissions unchanged.")
                } else {
                    translate("Continuing without extra project permissions.")
                }
                .into(),
            ));
            return;
        }
        if !review.is_for_project(self.project_root.as_ref())
            || burin_tui_permissions::workspace_is_untrusted_read_only(&self.project_root)
            || !self.restart_harn_supported
            || self.session_id.is_none()
            || self.turn_in_flight()
        {
            self.set_ui_notice_sticky(Some(
                translate(
                    "Project permissions were not saved. Reopen this folder to review its access.",
                )
                .into(),
            ));
            return;
        }
        let result = if choice == REVOKE_PROJECT_PERMISSIONS {
            revoke_project_sandbox_policy(self.project_root.as_ref(), Some(review.sha256()))
        } else {
            approve_project_sandbox_review(&review)
        };
        match result {
            Ok(_) => {
                let (_, discarded) = self.hand_back_unsent();
                self.ignore_late_turn_frames = true;
                self.restart_harn_requested = true;
                let saved = translate("Permissions saved. Reconnecting to apply them.");
                self.set_ui_notice_sticky(Some(format!("{saved}{discarded}")));
            }
            Err(error) if error.downcast_ref::<ProjectPolicyChanged>().is_some() => {
                self.refresh_project_permissions();
                self.set_ui_notice_sticky(Some(
                    translate("The project permissions file changed. Review it again before allowing it.")
                        .into(),
                ));
            }
            Err(_) => self.set_ui_notice_sticky(Some(
                translate("Could not confirm that project permissions were saved. Reopen this folder to check its access.").into(),
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::{apply_action, resolve_key, Action};
    use burin_tui_engine::ChannelTransport;
    use burin_tui_permissions::permission_policy::{record_workspace_trust, TrustDecision};
    use burin_tui_util::test_env::EnvGuard;
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    use std::fs;

    struct Fixture {
        _guard: EnvGuard,
        root: tempfile::TempDir,
        home: tempfile::TempDir,
    }

    impl Fixture {
        fn new() -> Self {
            let root = tempfile::tempdir().unwrap();
            let home = tempfile::tempdir().unwrap();
            let guard = EnvGuard::new(&[
                "HOME",
                "USERPROFILE",
                "BURIN_HOME",
                "BURIN_SANDBOX_CONFIG",
                "BURIN_PROJECT_SANDBOX_CONFIG",
                "BURIN_TUI_CONFIG_DIR",
            ]);
            guard.set("HOME", home.path());
            guard.set("USERPROFILE", home.path());
            guard.set("BURIN_HOME", home.path());
            guard.set("BURIN_SANDBOX_CONFIG", home.path().join("sandbox.json"));
            fs::write(home.path().join("sandbox.json"), "{}").unwrap();
            fs::create_dir_all(root.path().join(".burin")).unwrap();
            fs::write(
                root.path().join(".burin/sandbox.json"),
                r#"{"process":{"grants":["burin-build-slots"]}}"#,
            )
            .unwrap();
            Self {
                _guard: guard,
                root,
                home,
            }
        }

        fn app(&self) -> App {
            let root = self.root.path().canonicalize().unwrap();
            let root = root.to_str().unwrap();
            record_workspace_trust(root, TrustDecision::Trust, "2026-11-01T00:00:00Z").unwrap();
            let mut app = App::new_with_project_root(root);
            app.session_id = Some("permissions-test".into());
            app.project_permissions.enabled = true;
            app.project_permissions.review = Some(
                burin_tui_engine::review_project_sandbox_policy(std::path::Path::new(root))
                    .unwrap(),
            );
            assert!(app.offer_project_permissions());
            app
        }
    }

    #[test]
    fn project_permission_copy_reaches_the_terminal_without_changing_the_default_choice() {
        let fx = Fixture::new();
        let mut app = fx.app();
        app.approval.as_mut().unwrap().state.toggle_description();
        let pending = app.approval.as_ref().unwrap();
        let title = translate("This project asks for extra permissions");
        assert_eq!(pending.request.tool_name, title);
        assert_eq!(
            pending.state.selected_option(&pending.request).unwrap().id,
            "skip_project_permissions"
        );
        assert_eq!(pending.request.options[1].id, ALLOW_PROJECT_PERMISSIONS);
        let detail = pending.request.detail.as_ref().unwrap();
        let roots = app
            .project_permissions
            .review
            .as_ref()
            .unwrap()
            .requested_write_roots();
        assert!(
            !roots.is_empty(),
            "the card must exercise a concrete writable path"
        );
        for path in roots {
            let shown = path
                .strip_prefix(fx.home.path())
                .map(|rest| format!("~/{}", rest.display()))
                .unwrap_or_else(|_| path.display().to_string());
            assert!(detail.contains(&shown), "{detail}");
        }
        for width in [80, 120] {
            let mut terminal =
                ratatui::Terminal::new(ratatui::backend::TestBackend::new(width, 32)).unwrap();
            terminal
                .draw(|frame| {
                    crate::view::draw(
                        frame,
                        &app.view(),
                        &burin_tui_render::RenderConfig::default(),
                    );
                })
                .unwrap();
            let cells = terminal
                .backend()
                .buffer()
                .content
                .chunks(usize::from(width))
                .map(|row| {
                    let mut text = String::new();
                    let mut column = 0;
                    while column < row.len() {
                        let symbol = row[column].symbol();
                        let occupied = ratatui::text::Line::raw(symbol).width().max(1);
                        for continuation in row.iter().skip(column + 1).take(occupied - 1) {
                            assert_eq!(continuation.symbol(), " ", "wide glyph continuation");
                        }
                        text.push_str(symbol);
                        column += occupied;
                    }
                    text
                })
                .collect::<Vec<_>>()
                .join("\n");
            assert!(cells.contains(title), "{width}: {cells}");
            assert!(
                cells.contains(translate("Project permissions")),
                "{width}: {cells}"
            );
            assert!(cells.contains(".burin/sandbox.json"), "{width}: {cells}");
            for option in &pending.request.options {
                assert!(cells.contains(&option.label), "{width}: {cells}");
            }
        }
    }

    #[test]
    fn skip_and_escape_grant_nothing_and_send_no_wire_reply() {
        let fx = Fixture::new();
        let (transport, mut requests) = ChannelTransport::for_test();
        for action in [Action::ModalConfirm, Action::ModalDismiss] {
            let mut app = fx.app();
            let pending = app.approval.as_ref().unwrap();
            assert_eq!(
                pending.state.selected_option(&pending.request).unwrap().id,
                "skip_project_permissions"
            );
            apply_action(&mut app, &transport, action).unwrap();
            assert!(!app.offer_project_permissions());
            assert!(!app.restart_harn_requested);
            assert_eq!(
                fs::read_to_string(fx.home.path().join("sandbox.json")).unwrap(),
                "{}"
            );
            assert!(!fx.home.path().join(".burin/build-slots").exists());
            assert!(requests.try_recv().is_err());
        }
    }

    #[test]
    fn slash_and_settings_can_reopen_and_revoke_project_permissions() {
        let fx = Fixture::new();
        let (transport, _) = ChannelTransport::for_test();
        let mut app = fx.app();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        let command = burin_tui_commands::parse::parse("/sandbox").unwrap();
        let mut context = crate::commands::AppCommandContext::new(&mut app, &transport);
        assert!(
            burin_tui_commands::dispatch::dispatch(&mut context, &command)
                .unwrap()
                .is_none()
        );
        let request = &app.approval.as_ref().unwrap().request;
        assert_eq!(
            request.tool_name,
            translate("This project asks for extra permissions")
        );
        assert!(!request.action_summary.contains("sandbox.json"));
        assert!(!request
            .detail
            .as_deref()
            .unwrap()
            .contains("Changes need another review"));
        let typed = vec![serde_json::json!({"type": "text", "text": "typed early"})];
        app.enqueue_prompt(
            "typed early",
            typed,
            None,
            Default::default(),
            crate::core::app::queued_prompts::PromptQueueOrigin::New,
        );
        apply_action(&mut app, &transport, Action::ModalDown).unwrap();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(app.restart_harn_requested);
        assert_eq!(app.composer.text(), "typed early", "handed back, not lost");
        app.restart_harn_requested = false;
        app.open_overlay(burin_tui_state::Overlay::Settings);
        app.overlay_data
            .settings
            .focus_field(crate::core::SettingsFieldId::ProjectPermissions);
        apply_action(&mut app, &transport, Action::SettingsActivate).unwrap();
        assert_eq!(
            app.approval.as_ref().unwrap().request.options[1].id,
            REVOKE_PROJECT_PERMISSIONS
        );
        apply_action(&mut app, &transport, Action::ModalDown).unwrap();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(app.restart_harn_requested);
        let saved: Value =
            serde_json::from_str(&fs::read_to_string(fx.home.path().join("sandbox.json")).unwrap())
                .unwrap();
        assert!(saved.get("approved_project_policies").is_none());
    }

    #[test]
    fn reopening_workspace_trust_can_make_a_trusted_folder_read_only() {
        let fx = Fixture::new();
        let (transport, _) = ChannelTransport::for_test();
        let mut app = fx.app();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        app.open_overlay(burin_tui_state::Overlay::Settings);
        app.overlay_data
            .settings
            .focus_field(crate::core::SettingsFieldId::WorkspaceTrust);
        apply_action(&mut app, &transport, Action::SettingsActivate).unwrap();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(burin_tui_permissions::workspace_is_untrusted_read_only(
            &app.project_root
        ));
    }

    #[test]
    fn enter_over_a_draft_cannot_allow_permissions_but_explicit_choice_can() {
        let fx = Fixture::new();
        let mut app = fx.app();
        let (transport, mut requests) = ChannelTransport::for_test();
        apply_action(&mut app, &transport, Action::ModalDown).unwrap();
        app.composer.set_text("keep my draft");
        let map = burin_tui_input::KeyMap::defaults();
        let mut resolver = burin_tui_input::ChordResolver::new(&map);
        let action = resolve_key(
            &app,
            &mut resolver,
            KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE),
        );
        assert_eq!(action, Action::Ignore);
        assert_eq!(app.composer.text(), "keep my draft");
        assert!(!fx.home.path().join(".burin/build-slots").exists());
        app.composer.set_text("");
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(app.restart_harn_requested);
        assert!(fx.home.path().join(".burin/build-slots").is_dir());
        let saved: Value =
            serde_json::from_str(&fs::read_to_string(fx.home.path().join("sandbox.json")).unwrap())
                .unwrap();
        assert_eq!(
            saved["approved_project_policies"].as_array().unwrap().len(),
            1
        );
        assert!(
            requests.try_recv().is_err(),
            "a local card never replies to a model waitpoint"
        );
    }

    #[test]
    fn teardown_and_stale_folder_cannot_grant_access() {
        let fx = Fixture::new();
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = fx.app();
        assert!(app.answer_pending_approval_cancelled(&transport).unwrap());
        assert!(requests.try_recv().is_err());
        let mut app = fx.app();
        let other = tempfile::tempdir().unwrap();
        app.project_root = other.path().to_string_lossy().into_owned();
        apply_action(&mut app, &transport, Action::ModalDown).unwrap();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(!app.restart_harn_requested);
        assert!(!fx.home.path().join(".burin/build-slots").exists());
    }

    #[test]
    fn refresh_cannot_replace_the_snapshot_behind_a_mounted_card() {
        let fx = Fixture::new();
        let mut app = fx.app();
        let shown = app
            .project_permissions
            .review
            .as_ref()
            .unwrap()
            .sha256()
            .to_string();
        fs::write(fx.root.path().join(".burin/sandbox.json"), "{}").unwrap();
        app.refresh_project_permissions();
        assert_eq!(
            app.project_permissions.review.as_ref().unwrap().sha256(),
            shown
        );
        let (transport, mut requests) = ChannelTransport::for_test();
        apply_action(&mut app, &transport, Action::ModalDown).unwrap();
        apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
        assert!(!app.restart_harn_requested);
        assert_eq!(
            fs::read_to_string(fx.home.path().join("sandbox.json")).unwrap(),
            "{}"
        );
        assert!(!fx.home.path().join(".burin/build-slots").exists());
        assert!(requests.try_recv().is_err());
    }
}
