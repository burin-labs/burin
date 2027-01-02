//! The assistant's first-run folder card: one list, one Yes, one No.
//!
//! The list is the git repositories discovery found under the home folder,
//! each checked. Enter on a folder unchecks or rechecks it; Yes saves the
//! checked ones as the folders the assistant may read, edit and start workers
//! in, and reconnects so the session mounts them. No saves the answer and
//! nothing else, so the card does not return. Esc leaves it for next time.
//!
//! The list and its rules belong to `folder_consent` in the permissions crate;
//! this module only presents them. The card is local: no Harn waitpoint is
//! behind it, so no answer ever reaches the wire.

use std::path::PathBuf;

use burin_tui_permissions::permission_policy::folder_consent::{
    self, ConsentAnswer, DiscoveryLimits,
};
use burin_tui_render::{ApprovalOption, ApprovalRequest, ApprovalState};
use burin_tui_util::localization::translate;
use serde_json::Value;

use super::{App, ApprovalReplyKind, PendingApproval};

pub(crate) use burin_tui_render::approval::FOLDER_CONSENT_REQUEST;
pub(crate) const FOLDER_CONSENT_YES: &str = "folder_consent_yes";
pub(crate) const FOLDER_CONSENT_NO: &str = "folder_consent_no";
const FOLDER_ROW_PREFIX: &str = "folder_consent_row:";

#[derive(Default)]
pub(crate) struct FolderConsent {
    /// Each listed folder and whether it is checked.
    folders: Vec<(PathBuf, bool)>,
    /// Discovery stopped at a limit, so the list may be incomplete.
    truncated: bool,
    /// Asked once per launch; Esc defers to the next one.
    pending: bool,
}

impl App {
    /// Offer the card in this assistant session when the person has never
    /// answered it. Discovery is bounded, so this costs at most a moment.
    pub fn enable_folder_consent(&mut self) {
        if folder_consent::consent_answered() {
            return;
        }
        let Some(home) = burin_tui_util::paths::home_dir() else {
            return;
        };
        let found = folder_consent::discover_repositories(&home, DiscoveryLimits::default());
        let mut folders: Vec<PathBuf> = folder_consent::consented_folders();
        for repo in found.repos {
            if !folders.iter().any(|kept| repo.starts_with(kept)) {
                folders.push(repo);
            }
        }
        if folders.is_empty() {
            return;
        }
        self.folder_consent = FolderConsent {
            folders: folders.into_iter().map(|folder| (folder, true)).collect(),
            truncated: found.truncated,
            pending: true,
        };
    }

    /// Record a composer message as the person's own words. Only text typed
    /// here can name a folder for the assistant's folder tool; see
    /// `HostSessionState::typed_words`.
    pub(crate) fn note_typed_words(&self, text: &str) {
        let starts_turn = !(self.is_turn_active() || self.prompt_deliveries.has_live());
        self.host_session_controls
            .note_typed_words(text, starts_turn);
    }

    /// After a turn that changed the folder list, or in which the folder was
    /// trusted, reconnect once nothing is running or waiting, so the next turn
    /// starts with it.
    fn apply_folder_edits(&mut self) -> bool {
        if self.turn_in_flight()
            || self.restart_harn_requested
            || !self.restart_harn_supported
            || self.prompt_deliveries.has_live()
            || !self.queued_prompts.is_empty()
        {
            return false;
        }
        let trusted = std::mem::take(&mut self.restart_after_turn);
        if !self.host_session_controls.take_folders_changed() {
            self.restart_harn_requested = trusted;
            return trusted;
        }
        self.restart_harn_requested = true;
        self.set_ui_notice_sticky(Some(
            translate("Folder list changed. Reconnecting so Burin uses it.").into(),
        ));
        true
    }

    pub(crate) fn offer_folder_consent(&mut self) -> bool {
        if self.apply_folder_edits() {
            return true;
        }
        if !self.folder_consent.pending
            || self.should_quit
            || self.card_must_wait()
            || self.ui.overlay().is_open()
            || self.restart_harn_requested
            || self.turn_in_flight()
        {
            return false;
        }
        self.folder_consent.pending = false;
        let default = self.folder_consent.folders.len() + 1;
        self.mount_folder_consent(default);
        true
    }

    fn mount_folder_consent(&mut self, selected: usize) {
        let home = burin_tui_util::paths::home_dir();
        let mut options: Vec<ApprovalOption> = self
            .folder_consent
            .folders
            .iter()
            .enumerate()
            .map(|(index, (folder, checked))| {
                let mark = if *checked { "[x]" } else { "[ ]" };
                let label = format!("{mark} {}", folder_consent::shown(folder, home.as_deref()));
                ApprovalOption::approve(format!("{FOLDER_ROW_PREFIX}{index}"), label)
            })
            .collect();
        options.push(
            ApprovalOption::approve(
                FOLDER_CONSENT_YES,
                translate("Yes, use the checked folders"),
            )
            .with_accelerator('y'),
        );
        options.push(
            ApprovalOption::deny(
                FOLDER_CONSENT_NO,
                translate("No, keep Burin out of my folders"),
            )
            .with_accelerator('n'),
        );
        let mut detail = vec![
            translate("Burin found these git folders in your home folder. Press Enter on a folder to leave it out.").to_string(),
            translate("Personal folders such as Documents, Downloads, Photos and Mail are never listed, and your home folder itself is never used.").to_string(),
        ];
        if self.folder_consent.truncated {
            detail.push(
                translate(
                    "Burin stopped looking after these. Add others later by saying \"add ~/path\".",
                )
                .to_string(),
            );
        }
        self.approval = Some(PendingApproval {
            request: ApprovalRequest {
                request_id: FOLDER_CONSENT_REQUEST.into(),
                tool_name: translate("Choose the folders to read and edit").into(),
                action_summary: String::new(),
                detail: Some(detail.join("\n")),
                options,
                diff_preview: None,
                execution_context: Vec::new(),
                locations: Vec::new(),
                tool_description: Some(
                    translate("Burin and the workers it starts may read, edit and run commands in the checked folders. Change the list any time by saying \"add ~/path\" or \"stop using ~/path\".").into(),
                ),
                tool_schema_changed: false,
                risk_reason: None,
                person_only: false,
                workspace_trust_note: None,
            },
            state: ApprovalState::with_selected(selected),
            wire_id: Value::Null,
            reply_kind: ApprovalReplyKind::AcpPermission,
            program_reply: None,
            grants_workspace_trust: false,
            session_command: None,
            tool_call_id: None,
        });
    }

    /// Answer the card. `choice` is the highlighted option id; an empty
    /// choice (Esc) leaves the question for the next launch.
    pub(crate) fn answer_folder_consent(&mut self, choice: &str, selected: usize) {
        if let Some(index) = choice
            .strip_prefix(FOLDER_ROW_PREFIX)
            .and_then(|index| index.parse::<usize>().ok())
        {
            if let Some((_, checked)) = self.folder_consent.folders.get_mut(index) {
                *checked = !*checked;
            }
            self.mount_folder_consent(selected);
            return;
        }
        let answer = match choice {
            FOLDER_CONSENT_YES => ConsentAnswer::Yes,
            FOLDER_CONSENT_NO => ConsentAnswer::No,
            _ => {
                self.set_ui_notice(Some(
                    translate("Burin will ask about your folders next time.").into(),
                ));
                return;
            }
        };
        let checked: Vec<PathBuf> = self
            .folder_consent
            .folders
            .iter()
            .filter(|(_, checked)| *checked)
            .map(|(folder, _)| folder.clone())
            .collect();
        let now = burin_tui_util::timestamp::now_iso();
        match folder_consent::record_consent(&checked, answer, &now) {
            Ok(granted) if !granted.is_empty() && self.restart_harn_supported => {
                let (_, discarded) = self.hand_back_unsent();
                self.ignore_late_turn_frames = true;
                self.restart_harn_requested = true;
                let saved = translate("Folders saved. Reconnecting so Burin can use them.");
                self.set_ui_notice_sticky(Some(format!("{saved}{discarded}")));
            }
            Ok(granted) if !granted.is_empty() => self.set_ui_notice(Some(
                translate("Folders saved. Burin can use them from its next session.").into(),
            )),
            Ok(_) => self.set_ui_notice(Some(
                translate(
                    "Burin will stay out of your folders. Say \"add ~/path\" to let it use one.",
                )
                .into(),
            )),
            Err(error) => self.set_ui_notice_sticky(Some(format!(
                "{} {error}",
                translate("Folders were not saved:")
            ))),
        }
    }
}

#[cfg(test)]
#[path = "folder_consent_tests.rs"]
mod tests;
