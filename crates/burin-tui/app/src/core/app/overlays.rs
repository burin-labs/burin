//! Overlay and picker lifecycle, plus composer input history.
//!
//! Which modal is open, what data it was seeded with, and the setup guide's
//! first-run behavior.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use anyhow::Result;
use burin_tui_state::{Overlay, StatusNotice};
use burin_tui_util::{model_catalog, setup_guide};
use burin_tui_widgets::ListPicker;

use crate::view::selected_model_label;

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::mcp::mcp_picker_items;
use super::session_picker::sessions_picker_items;
use super::*;

impl App {
    /// True iff a modal/overlay currently owns keyboard focus (the approval
    /// modal or a mounted overlay). The loop routes keys to the overlay/modal
    /// instead of the composer while this is true.
    pub fn modal_active(&self) -> bool {
        self.approval.is_some() || self.ui.overlay().is_open()
    }

    /// Mount an overlay, seeding the picker for the model/sessions surfaces so
    /// the list is interactive immediately.
    pub fn open_overlay(&mut self, overlay: Overlay) {
        if overlay == Overlay::Settings && self.ui.overlay() != Overlay::Settings {
            self.overlay_data.settings.show_all_sections();
        }
        // Reaching for another surface is the same "moved on" answer as
        // starting a turn. Resolve the trust card rather than letting it paint
        // over the overlay the user just opened — the approval modal outranks
        // overlays in the view, so leaving it mounted hides them entirely.
        self.decline_pending_workspace_trust_card();
        self.prepare_overlay_data(overlay);
        self.model_picker = if overlay == Overlay::ModelPicker {
            let catalog = model_catalog::ProviderCatalog::load_for_project(&self.project_root);
            if catalog.is_none() {
                self.set_ui_notice(Some(
                    "No provider catalog found for the model picker.".to_string(),
                ));
            }
            let project_root = self.project_root.clone();
            let current = self.host_session_controls.selected_model();
            let current = format!("{}:{}", current.provider, current.model);
            catalog.map(|catalog| ModelPickerState::new(&project_root, catalog, Some(&current)))
        } else {
            None
        };
        self.picker = match overlay {
            Overlay::ModelPicker => None,
            Overlay::SessionsPicker => {
                let (items, notice) =
                    sessions_picker_items(&self.project_root, self.session_id.as_deref());
                if let Some(notice) = notice {
                    self.set_ui_notice(Some(notice));
                }
                Some(ListPicker::new(items))
            }
            Overlay::McpPicker => Some(ListPicker::new(mcp_picker_items(&self.mcp_picker_entries))),
            Overlay::RewindPicker => Some(ListPicker::new(self.rewind_picker_items())),
            Overlay::RewindScopePicker => Some(ListPicker::new(self.rewind_scope_picker_items())),
            _ => None,
        };
        self.ui.set_overlay(overlay);
    }

    /// Close any mounted overlay + drop its picker. Also clears any pending
    /// "return to parent overlay" hint so it never leaks into a later flow.
    pub fn close_overlay(&mut self) {
        self.ui.close_overlay();
        self.picker = None;
        self.model_picker = None;
        self.overlay_return = None;
    }

    /// Return to the overlay that launched the current sub-picker/editor (e.g.
    /// the Settings overlay that opened the model picker), or close entirely
    /// when there is no parent. Used by both confirm and dismiss so a
    /// Settings-launched picker lands back on Settings, not the transcript.
    pub fn return_or_close_overlay(&mut self) {
        match self.overlay_return.take() {
            Some(parent) => self.open_overlay(parent),
            None => self.close_overlay(),
        }
    }

    fn prepare_overlay_data(&mut self, overlay: Overlay) {
        match overlay {
            Overlay::SetupGuide => {
                self.refresh_setup_guide();
            }
            Overlay::Changelog => {
                self.overlay_data.changelog_lines = load_changelog_preview(&self.project_root);
            }
            Overlay::FeedbackModal => {
                let draft = if self.pending_credential_entry.is_some() {
                    String::new()
                } else {
                    self.composer.text()
                };
                self.overlay_data.feedback =
                    feedback_pane(&self.project_root, self.session_id.as_deref(), &draft);
            }
            Overlay::Channels => {
                self.overlay_data.channels = channel_pane(
                    &self.project_root,
                    self.session_id.as_deref(),
                    &self.harn_timeline,
                );
            }
            Overlay::Subagents => {
                self.refresh_subagents_overlay();
            }
            Overlay::Prompts => {
                self.overlay_data.prompts = prompt_catalog_pane(&self.project_root);
            }
            Overlay::SkillCatalog => {
                self.overlay_data.skills = skill_catalog_pane(&self.project_root);
            }
            Overlay::TranscriptSearch => {
                self.overlay_data.transcript_search = TranscriptSearchPane::default();
            }
            Overlay::PromptHistorySearch => {
                // Snapshot the history newest-first for the reverse-search list.
                let entries: Vec<String> =
                    self.input_history.entries().iter().rev().cloned().collect();
                self.overlay_data.prompt_history_search = PromptHistorySearchPane {
                    query: String::new(),
                    selected: 0,
                    entries,
                };
            }
            Overlay::Review => {
                // The pane is populated live from the turn's edit tool calls;
                // opening only re-clamps the cursor against the staged set.
                self.overlay_data.review.clamp_view();
                if self.overlay_data.review.staged_file_count() == 0 {
                    self.set_ui_notice(Some(
                        "No agent edits staged for review this turn.".to_string(),
                    ));
                }
            }
            Overlay::Settings => {
                self.overlay_data.settings.set_privacy(
                    super::super::settings_config::load_privacy(
                        self.settings_config_path.as_deref(),
                    ),
                );
                // Snapshot the persisted config + live runtime state into the
                // pane. Edits persist back on each change (see `apply_action`).
                self.overlay_data.settings.set_config(
                    super::super::settings_config::load_session(
                        self.settings_config_path.as_deref(),
                    ),
                    super::super::settings_config::load_notification(
                        self.settings_config_path.as_deref(),
                    ),
                    super::super::settings_config::load_session_titles(
                        self.settings_config_path.as_deref(),
                    ),
                );
                self.seed_settings_runtime();
            }
            _ => {}
        }
    }

    /// Refresh the Settings pane's display-only mirror of the session-runtime
    /// settings (mode/theme/model/approval/apply-mode/accessibility/spend and the
    /// debug/verbose toggles). Called on open and after each runtime edit.
    pub fn seed_settings_runtime(&mut self) {
        let limits = self.runtime.spend_limits();
        let spend_limit = match (limits.max_cost_usd, limits.max_tokens) {
            (Some(cost), Some(tokens)) => format!("${cost:.2} / {tokens} tok"),
            (Some(cost), None) => format!("${cost:.2}"),
            (None, Some(tokens)) => format!("{tokens} tok"),
            (None, None) => "no cap".to_string(),
        };
        self.overlay_data.settings.set_runtime(SettingsRuntimeView {
            mode: self.runtime.mode().as_str().to_string(),
            theme: self.theme.clone(),
            model_label: selected_model_label(
                &self.project_root,
                &self.host_session_controls.selected_model(),
            )
            .combined(),
            approval: self.approval_rung.name.to_string(),
            mid_turn_delivery: self.mid_turn_delivery.as_str().to_string(),
            apply_mode: self.fs_apply_mode.label().to_string(),
            accessibility: self.accessibility_mode.as_str().to_string(),
            spend_limit,
            verbose: self.ui.verbose_tool_calls(),
            density: self.ui.density(),
            status_line_detail: self.ui.status_line_detail(),
            debug: self.ui.debug_enabled(),
        });
        let selected = self.host_session_controls.selected_model();
        self.overlay_data.settings.data_controls = Some(burin_tui_engine::data_controls_preview(
            &selected.provider,
            &selected.model,
            self.settings_config_path.as_deref(),
        ));
    }

    pub fn refresh_subagents_overlay(&mut self) {
        let previous_handoff = self.overlay_data.subagents.last_handoff.clone();
        self.overlay_data.subagents = subagent_pane(&self.project_root, self.session_id.as_deref());
        if self.overlay_data.subagents.last_handoff.is_none() {
            self.overlay_data.subagents.last_handoff = previous_handoff;
        }
    }

    pub fn refresh_setup_guide(&mut self) {
        let selected = self.host_session_controls.selected_model();
        let selected = setup_guide::ActiveSelection::new(&selected.provider, &selected.model);
        self.setup_guide = super::load_setup_guide(&self.project_root, selected.as_ref());
    }

    pub fn open_privacy_settings(&mut self) {
        self.open_overlay(Overlay::Settings);
        self.overlay_data.settings.show_privacy_only();
    }

    pub fn maybe_open_startup_setup_guide(&mut self) {
        if self.approval.is_some() || self.ui.overlay().is_open() {
            return;
        }
        self.refresh_setup_guide();
        if self.setup_guide.should_auto_open() {
            self.open_overlay(Overlay::SetupGuide);
        }
    }

    pub fn dismiss_setup_guide(&mut self) -> Result<String, String> {
        let path = setup_guide::dismiss()?;
        self.refresh_setup_guide();
        if self.ui.overlay() == Overlay::SetupGuide {
            self.close_overlay();
        }
        Ok(format!(
            "Dismissed setup guide. State saved to {}.",
            path.display()
        ))
    }

    pub fn reset_setup_guide_dismissal(&mut self) -> Result<String, String> {
        let notice = match setup_guide::reset_dismissal()? {
            Some(path) => burin_tui_util::localized_format!(
                "Reset setup guide dismissal by removing {}.",
                path.display()
            ),
            None => {
                burin_tui_util::localization::translate("Setup guide dismissal was already reset.")
                    .to_string()
            }
        };
        self.refresh_setup_guide();
        Ok(notice)
    }

    pub fn refresh_channel_overlay(&mut self) {
        if self.ui.overlay() == Overlay::Channels {
            self.overlay_data.channels = channel_pane(
                &self.project_root,
                self.session_id.as_deref(),
                &self.harn_timeline,
            );
        }
    }

    /// Advance the running-state animation by one frame.
    pub fn advance_spinner_frame(&mut self) {
        self.spinner_frame = self.spinner_frame.wrapping_add(1);
    }

    /// Append a submitted prompt to the project-local input history (#4051) and
    /// refresh the in-memory snapshot. No-op for empty/whitespace or a line
    /// identical to the most recent entry (consecutive-dedup, applied inside
    /// `input_history::append`).
    pub fn record_input_history(&mut self, line: &str) {
        use burin_tui_util::input_history;
        input_history::append(&self.project_root, line, input_history::HISTORY_CAP);
        self.input_history = input_history::load(&self.project_root, input_history::HISTORY_CAP);
    }

    /// Clear any in-progress Up/Down recall, discarding the saved draft. Called
    /// on submit and whenever the user starts authoring fresh text.
    pub fn reset_history_recall(&mut self) {
        self.history_recall_cursor = None;
        self.history_recall_draft = None;
    }

    /// Step one entry *older* in the prompt history (Up / Ctrl+P semantics).
    /// The first step off a live draft saves the whole composer so
    /// stepping back Down can restore it.
    pub fn history_recall_prev(&mut self) {
        if self.pending_credential_entry.is_some() {
            return;
        }
        let len = self.input_history.len();
        if len == 0 {
            // Subtle, non-durable hint so an empty history reads as "nothing yet"
            // rather than a dead key. Transient (status bar only, no scrollback
            // row) so it never accumulates.
            self.ui.set_notice(Some(StatusNotice::transient(
                burin_tui_util::localization::translate(
                    "No prompt history yet — your submitted prompts appear here.",
                ),
            )));
            return;
        }
        let next = match self.history_recall_cursor {
            // Live draft: save it, then jump to the newest entry.
            None => {
                self.history_recall_draft = Some(std::mem::take(&mut self.composer));
                len - 1
            }
            // Already at the oldest entry: stay put.
            Some(0) => return,
            Some(cursor) => cursor - 1,
        };
        self.history_recall_cursor = Some(next);
        self.composer.set_text(&self.input_history.entries()[next]);
    }

    /// Step one entry *newer* in the prompt history (Down / Ctrl+N semantics).
    /// Stepping Down past the newest entry restores the saved live draft.
    pub fn history_recall_next(&mut self) {
        if self.pending_credential_entry.is_some() {
            return;
        }
        let Some(cursor) = self.history_recall_cursor else {
            return;
        };
        let len = self.input_history.len();
        if cursor + 1 < len {
            let next = cursor + 1;
            self.history_recall_cursor = Some(next);
            self.composer.set_text(&self.input_history.entries()[next]);
        } else {
            // Past the newest entry: restore the draft and drop the cursor.
            self.composer = self.history_recall_draft.take().unwrap_or_default();
            self.history_recall_cursor = None;
        }
    }
}
