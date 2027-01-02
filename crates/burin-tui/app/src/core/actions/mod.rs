mod bang;
mod command_text;
mod composer_menu;
mod editor;
mod image;
mod modal;
mod plan_workspace;
mod previews;
mod settings;
mod submit;

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_input::{ChordResolver, KeyChord, Resolved};
use burin_tui_render::{DEFAULT_LARGE_PASTE_THRESHOLD_LINES, FOLLOW_TRANSCRIPT_TAIL};
use burin_tui_state::{AgentMode, Overlay};
use burin_tui_util::format::format_bytes;

use crate::commands::tool_calls::copy_assistant_message_to_clipboard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyEventKind, KeyModifiers};

use super::{
    app::{App, ComposerMenuKind},
    events::cancel_turn,
    overlay_data::{
        prompt_history_search_results, transcript_search_results,
        PROMPT_HISTORY_SEARCH_RESULT_LIMIT, TRANSCRIPT_SEARCH_RESULT_LIMIT,
    },
    review_apply::apply_review_decisions,
};

// Helpers this dispatcher wires but that no other module reaches.
use composer_menu::{confirm_composer_menu, refresh_composer_menu};
mod private_input;
use editor::launch_external_editor;
use settings::{
    apply_settings_activate, apply_settings_adjust, apply_settings_toggle, persist_settings_field,
};

// Re-export the submodule items that the rest of `core` reaches through
// `super::actions::*` (runtime/events/tests) so their paths stay stable after
// the split. `confirm_modal` / `dismiss_modal` / `submit_prompt` are also
// called from `apply_action` below.
pub(in crate::core) use modal::{approval_accelerator, confirm_modal, dismiss_modal};
pub use previews::approval_request_from_params;
#[cfg(test)]
pub(in crate::core) use previews::approval_request_from_params_with_reader;
pub(in crate::core) use previews::{
    approval_request_from_fields_with_reader, external_action_approval_request,
    record_permission_preview_on_tool_call, record_tool_input_preview,
    session_recap_tool_presentation, tool_output_preview, tool_output_progress_preview,
};
pub(in crate::core) use submit::{
    cancel_pending_checkpoint_submission, deliver_pending_checkpoint_submission,
    run_deferred_conversation_command, submit_held_prompt, submit_prompt,
};
#[cfg(test)]
pub(in crate::core) use submit::{
    settle_pending_checkpoint_submission, submit_prompt_without_checkpoint,
};

// Image attach entry points: Ctrl+V paste (via `apply_action`) and the
// `/image <path>` command (via the app command context).
pub(crate) use image::attach_image_file;

// Reached from slash-command handlers and tests without exposing the editor
// implementation details.
pub(crate) use editor::{edit_file_in_place, edit_markdown_text};
#[cfg(test)]
pub(in crate::core) use previews::approval_summary;

/// An action the input layer resolved a key into. The loop turns these into
/// engine sends + state mutations. Kept as a small enum so the key-to-action
/// mapping is unit-testable without a terminal.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    /// Insert a literal character into the composer.
    Insert(char),
    /// A composer edit op (backspace/newline/cursor move/etc.).
    Edit(EditOp),
    /// Insert a bracketed-paste payload as one composer operation.
    Paste(String),
    PastePrivateInput,
    ToggleInputClipboard,
    /// Attach an image from the OS clipboard to the composer (Ctrl+V, #3219).
    /// Carries no payload — the clipboard is read in `apply_action` (only the
    /// app layer reaches the OS clipboard / fs).
    PasteImage,
    /// Switch to a model that can see the attached image (Ctrl+P).
    SwitchToImageModel,
    /// Submit the composer buffer as a `session/prompt` or slash command.
    Submit,
    /// Hand the composer buffer to `$VISUAL`/`$EDITOR`.
    LaunchEditor,
    /// Clear the composer buffer (Esc with a non-empty composer).
    ClearComposer,
    /// Esc on an idle, empty composer: a second one in quick succession opens
    /// the rewind picker.
    EscapeIdle,
    /// Load the previous (`-1`) or next (`1`) rewind branch.
    SwitchBranch(isize),
    /// Dismiss the grounded post-turn follow-up chips.
    DismissFollowUps,
    /// Accept a numbered follow-up chip and prefill the composer.
    AcceptFollowUp(usize),
    /// Cancel a pending hidden `/keys set <provider>` entry.
    CancelCredentialEntry,
    /// Leave the first-run guide and open hidden key entry for its provider.
    StartSetupKeyEntry,
    /// Open the shared privacy preferences from first-run setup.
    OpenPrivacySettings,
    /// Interrupt the in-flight turn (Esc while a turn is active): send ACP
    /// `session/cancel` for the active prompt and return the runtime to idle.
    CancelTurn,
    /// Cycle the agent mode (Shift+Tab).
    CycleMode,
    /// Quit the app.
    Quit,
    /// Scroll the transcript by a signed line delta.
    Scroll(i32),
    /// Open a non-composer overlay from a keybinding.
    OpenOverlay(Overlay),
    /// Toggle the runtime debug flag and open the diagnostics overlay
    /// (`Ctrl+D` / `tui.toggleDebug`), mirroring bare `/debug`.
    ToggleDebug,
    /// Copy the latest assistant message to the clipboard
    /// (`Ctrl+O` / `tui.copyLastAssistantMessage`), mirroring `/copy assistant`.
    CopyLastAssistantMessage,
    /// Advance the transcript to the next display density
    /// (`Ctrl+T` / `tui.transcript.cycleDensity`), and persist the choice.
    CycleTranscriptDensity,
    /// Write the whole transcript to a temporary markdown file and hand it to
    /// the platform's viewer (`Ctrl+X Ctrl+T` / `tui.transcript.openInEditor`).
    /// Read-only: nothing is read back.
    OpenTranscriptInEditor,
    // ---- Modal / overlay actions (only emitted while a modal is active) ----
    /// Move the modal/overlay selection up one row.
    ModalUp,
    /// Move the modal/overlay selection down one row.
    ModalDown,
    /// Move the selection of a full list by one page, down when true.
    ModalPage(bool),
    /// Move horizontally within a catalog family grid.
    ModelPickerLeft,
    ModelPickerRight,
    /// Confirm the highlighted modal option / overlay selection.
    ModalConfirm,
    /// Dismiss the modal/overlay (Esc): cancel an approval / close an overlay.
    ModalDismiss,
    /// Modified accelerator typed while the approval modal owns focus: select
    /// the option carrying this key's accelerator and confirm it in one press
    /// (e.g. `Ctrl+Y` approve, `Ctrl+N` deny). Bare printable keys remain
    /// composer input while the approval is pending.
    ApprovalAccelerator(char),
    /// Scroll the approval modal's detail body (diff/command preview) by a
    /// signed number of lines (PgUp/PgDn), so a large diff can be read before
    /// approving instead of being clipped. Clamped against the body length.
    ApprovalScrollDetail(i32),
    /// Show or hide the static model-visible tool description. The concrete
    /// proposal stays visible first; Tab owns this disclosure affordance.
    ApprovalToggleDescription,
    /// Type a character into the active picker's filter query.
    PickerQueryChar(char),
    /// Backspace the active picker's filter query.
    PickerQueryBackspace,
    /// Type a character into the transcript search overlay query.
    TranscriptSearchQueryChar(char),
    /// Backspace the transcript search overlay query.
    TranscriptSearchQueryBackspace,
    /// Move the transcript search result selection by a signed row delta.
    TranscriptSearchMove(i32),
    /// Jump the transcript window to the selected search result.
    TranscriptSearchJump,
    /// Recall the previous (older) prompt from input history into the composer
    /// (Up on an empty/first-row composer, #4051).
    HistoryRecallPrev,
    /// Recall the next (newer) prompt from input history, or restore the saved
    /// draft when stepping past the newest entry (Down, #4051).
    HistoryRecallNext,
    /// Type a character into the Ctrl+R prompt-history search query.
    PromptHistorySearchQueryChar(char),
    /// Backspace the Ctrl+R prompt-history search query.
    PromptHistorySearchQueryBackspace,
    /// Move the prompt-history search selection by a signed row delta.
    PromptHistorySearchMove(i32),
    /// Fill the composer with the selected prompt-history entry and close the
    /// overlay.
    PromptHistorySearchAccept,
    /// Move the review pane's file focus by a signed delta (`/review`, #2218).
    ReviewMoveFile(i32),
    /// Move the review pane's hunk focus within the focused file.
    ReviewMoveHunk(i32),
    /// Scroll the review pane's diff body by a signed line delta.
    ReviewScroll(i32),
    /// Toggle the discard mark on the review pane's focused hunk.
    ReviewToggleHunk,
    /// Clear every discard mark across the review pane's staged files.
    ReviewAcceptAll,
    /// Toggle the syntax-aware structural diff overlay (`/review`, #1506).
    ReviewToggleStructural,
    /// Apply the review pane's current accept/discard decisions.
    ReviewApply,
    /// Move the Settings overlay row cursor by a signed delta.
    SettingsMove(i32),
    /// Adjust the focused Settings row (`+1` next/on, `-1` prev/off): toggle a
    /// bool, cycle an enum, or step a number.
    SettingsAdjust(i32),
    /// Activate the focused Settings row (Enter): begin editing a text field,
    /// deep-link an action row, else adjust forward.
    SettingsActivate,
    /// Flip the focused Settings boolean row (Space/Enter). A no-op on
    /// non-boolean rows.
    SettingsToggle,
    /// Append a char to the Settings text-edit buffer.
    SettingsEditChar(char),
    /// Backspace the Settings text-edit buffer.
    SettingsBackspace,
    /// Commit the Settings text-edit buffer into the focused field.
    SettingsCommitEdit,
    /// Abandon the in-progress Settings text edit.
    SettingsCancelEdit,
    /// Edit the `/report` overlay's draft.
    SupportReport(super::SupportReportKey),
    /// Validate and send the `/report` draft.
    SupportReportSave,
    /// Cycle the collaborative plan workspace tabs.
    PlanCycleTab(i32),
    /// Type/edit within the plan Markdown textarea.
    PlanInsert(char),
    PlanEdit(EditOp),
    /// Persist the editor buffer as a new optimistic Harn revision.
    PlanSave,
    /// Round-trip the plan Markdown through `$VISUAL`/`$EDITOR`.
    PlanLaunchEditor,
    /// Scroll the rendered Markdown preview.
    PlanScroll(i32),
    /// Move among canonical plan comments.
    PlanMoveComment(i32),
    PlanBeginComment,
    PlanCommentInsert(char),
    PlanCommentBackspace,
    PlanCancelComment,
    PlanSubmitComment,
    PlanReopenComment,
    /// Ask the agent to revise the plan against every unresolved comment.
    PlanSubmitCommentsToAgent,
    /// Approve and execute this exact canonical revision (same as `/apply`).
    PlanApprove,
    /// Move the inline composer menu selection up.
    ComposerMenuUp,
    /// Move the inline composer menu selection down.
    ComposerMenuDown,
    /// Accept the inline composer menu selection.
    ComposerMenuConfirm,
    /// No-op (key consumed, nothing to do).
    Ignore,
}

/// Composer edit operations the loop applies to [`App::composer`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditOp {
    Backspace,
    Delete,
    Newline,
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    WordLeft,
    WordRight,
    /// Readline Ctrl+W / Alt+Backspace: delete the whitespace-delimited word
    /// before the caret.
    DeleteWordBefore,
    /// Readline Ctrl+U: delete from the line start to the caret.
    DeleteToLineStart,
    Undo,
    Redo,
}

/// Resolve one key into an [`Action`], given the current app + a chord
/// resolver. Command bindings (via the `input` keymap) win for chords;
/// otherwise typed characters flow into the composer; Enter submits; the
/// Esc-Esc chord cancels.
///
/// Quit precedence (matching the task): Ctrl+C always quits; `q` quits only
/// when the composer is empty (so it can be typed into a prompt); Esc-Esc
/// cancels (here: clears the composer / quits when already empty + idle).
pub fn resolve_key(app: &App, resolver: &mut ChordResolver<'_>, key: KeyEvent) -> Action {
    // Only react to presses (crossterm also emits Release/Repeat on some
    // platforms).
    if key.kind == KeyEventKind::Release {
        return Action::Ignore;
    }

    let stops = key.code == KeyCode::Esc
        || (key.code == KeyCode::Char('c') && key.modifiers.contains(KeyModifiers::CONTROL));
    // Plain characters answer no permission card, so a message goes on.
    let writes = matches!(key.code, KeyCode::Char(_))
        && key.modifiers.difference(KeyModifiers::SHIFT).is_empty()
        && !app.composer.text().is_empty()
        && !app.approval.as_ref().is_some_and(|open| open.is_question());
    if !stops && !writes && app.approval_ignores_keys() {
        return Action::Ignore;
    }

    // A mounted modal/overlay owns the keyboard: arrows navigate, Enter
    // confirms, Esc dismisses, and (for the pickers) printable chars + backspace
    // edit the filter query. Ctrl+C still quits everywhere.
    // The session-open workspace-trust card renders like a modal but does not
    // take the keyboard wholesale. It appears before the user has typed
    // anything, so a card that owned Ctrl+W would break composer editing for a
    // question the user is entitled to ignore, and one that owned Enter over a
    // draft would turn the first prompt's send into an answer. It owns only the
    // keys it advertises, and only while the composer is empty; everything else
    // routes as if it were not mounted. Its default answer — stay read-only —
    // is also what ignoring it does, so nothing is lost.
    if workspace_trust_card_pending(app) {
        if let Some(action) = workspace_trust_card_key(app, key) {
            return action;
        }
        if !app.ui.overlay().is_open() {
            return resolve_unmodal_key(app, resolver, key);
        }
    }
    if app.modal_active() {
        return resolve_modal_key(app, resolver, key);
    }

    resolve_unmodal_key(app, resolver, key)
}

/// True when the workspace-trust card is the pending approval.
fn workspace_trust_card_pending(app: &App) -> bool {
    app.approval.as_ref().is_some_and(|pending| {
        pending.request.request_id == burin_tui_render::WORKSPACE_TRUST_REQUEST_ID
    })
}

/// The keys that answer the trust card, and nothing else.
///
/// The accelerators are unconditional. Navigation — the `↑/↓ select · Enter
/// confirm · Esc deny` the card's own footer advertises — is claimed only while
/// the composer is empty, which is the state the card actually opens in. Once
/// there is a draft the composer wins: the user's Enter sends what they typed,
/// and their arrows move within it. Nothing is taken from the composer by this,
/// because an empty composer has nothing to send and no caret to move.
/// [`PendingApproval::owns_navigation`](crate::core::PendingApproval::owns_navigation)
/// owns that condition; the card's footer reads the same one.
///
/// Only the bare keys are claimed. Shift+Enter is the composer's soft newline —
/// how a multiline draft starts — so it stays the composer's even from empty.
fn workspace_trust_card_key(app: &App, key: KeyEvent) -> Option<Action> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    let shift = key.modifiers.contains(KeyModifiers::SHIFT);
    let owns_navigation = app
        .approval
        .as_ref()
        .is_some_and(|pending| pending.owns_navigation(&app.composer));
    match key.code {
        KeyCode::Char(c) if ctrl && !alt && matches!(c.to_ascii_lowercase(), 'y' | 'n') => {
            Some(Action::ApprovalAccelerator(c))
        }
        _ if ctrl || alt || shift || !owns_navigation => None,
        KeyCode::Up => Some(Action::ModalUp),
        KeyCode::Down => Some(Action::ModalDown),
        KeyCode::Enter => Some(Action::ModalConfirm),
        KeyCode::Esc => Some(Action::ModalDismiss),
        _ => None,
    }
}

/// Key routing with no modal in the way: composer menu, then keymap chords,
/// then raw composer text.
fn resolve_unmodal_key(app: &App, resolver: &mut ChordResolver<'_>, key: KeyEvent) -> Action {
    if app.pending_credential_entry.is_some() {
        return match (key.code, key.modifiers) {
            (KeyCode::Esc, _) => Action::CancelCredentialEntry,
            (KeyCode::Char('c'), KeyModifiers::CONTROL) => Action::Quit,
            (KeyCode::Char('v'), KeyModifiers::CONTROL) => Action::PastePrivateInput,
            (KeyCode::Char('g'), KeyModifiers::CONTROL) => Action::ToggleInputClipboard,
            (KeyCode::Char(character), modifiers)
                if modifiers.difference(KeyModifiers::SHIFT).is_empty() =>
            {
                Action::Insert(character)
            }
            _ => match resolve_composer_key(app, resolver, key) {
                action @ (Action::Edit(_) | Action::Submit | Action::CancelCredentialEntry) => {
                    action
                }
                _ => Action::Ignore,
            },
        };
    }
    if let Some(action) = resolve_composer_menu_key(app, key) {
        return action;
    }
    resolve_composer_key(app, resolver, key)
}

fn resolve_composer_key(app: &App, resolver: &mut ChordResolver<'_>, key: KeyEvent) -> Action {
    // Normalize the raw event so a declared `shift+<letter>` binding matches
    // regardless of how the terminal reports it (legacy uppercase-char+SHIFT
    // vs. Kitty shifted-char-no-modifier). See `KeyChord::from_event`.
    let chord = KeyChord::from_event(key);
    let resolved = resolver.resolve(chord);

    // A completed command binding takes precedence over raw text — but only
    // for chords that are NOT a plain typed character, so letters like `q`/`y`
    // still type into the composer unless the composer is empty (the quit
    // affordance) or the binding is a real modifier chord.
    match resolved {
        Resolved::Command(cmd) => command_to_action(app, &cmd, key),
        Resolved::Partial => Action::Ignore, // mid-chord; wait for the next key
        Resolved::None => raw_key_to_action(app, key),
    }
}

/// Translate a resolved command id into an [`Action`]. Unknown / not-yet-wired
/// commands fall back to the raw-key interpretation so typing still works.
pub(super) fn command_to_action(app: &App, command: &str, key: KeyEvent) -> Action {
    match command {
        "tui.exit" => Action::Quit,
        "tui.prompt.cycleMode" => Action::CycleMode,
        "tui.prompt.launchEditor" => Action::LaunchEditor,
        // Terminal bracketed paste of *text* arrives through [`Action::Paste`].
        // A raw Ctrl+V carries no text payload, so we treat it as the
        // image-paste affordance (#3219): read the OS clipboard and attach an
        // image if one is present (otherwise a hint notice). A literal `v` is
        // never inserted.
        "tui.prompt.paste" => Action::PasteImage,
        "tui.cancel" => {
            // Esc precedence (matching SOTA agentic TUIs): interrupting a live
            // turn wins over composer editing. When a turn is in flight, Esc
            // sends ACP `session/cancel`; otherwise it cancels hidden secret
            // entry, clears a non-empty composer, or no-ops when idle (Ctrl+C
            // is the quit path).
            // A prompt parked on its pre-turn checkpoint has the same claim on
            // Esc as a running turn: the user asked for it and it has not
            // reached the agent yet.
            if app.turn_in_flight() || !app.queued_prompts.is_empty() {
                Action::CancelTurn
            } else if app.pending_credential_entry.is_some() {
                Action::CancelCredentialEntry
            } else if app.composer.is_empty() && app.has_follow_up_suggestions() {
                Action::DismissFollowUps
            } else if app.composer.is_empty() {
                Action::EscapeIdle
            } else {
                Action::ClearComposer
            }
        }
        "tui.transcript.pageOlder" => Action::Scroll(-transcript_page_lines(app)),
        "tui.transcript.pageNewer" => Action::Scroll(transcript_page_lines(app)),
        "tui.openTranscriptSearch" => Action::OpenOverlay(Overlay::TranscriptSearch),
        "tui.prompt.historySearch" => Action::OpenOverlay(Overlay::PromptHistorySearch),
        "tui.openFeedbackModal" => Action::OpenOverlay(Overlay::FeedbackModal),
        "tui.openSessionOverview" => Action::OpenOverlay(Overlay::SessionOverview),
        "tui.toggleDebug" => Action::ToggleDebug,
        "tui.transcript.cycleDensity" => Action::CycleTranscriptDensity,
        "tui.transcript.openInEditor" => Action::OpenTranscriptInEditor,
        "tui.copyLastAssistantMessage" => Action::CopyLastAssistantMessage,
        "tui.prompt.moveLineStart" => Action::Edit(EditOp::Home),
        "tui.prompt.moveLineEnd" => Action::Edit(EditOp::End),
        // An empty composer has no word to move over, so there the same keys
        // step between rewind branches, as the header's `‹ 2/3 ›` advertises.
        "tui.prompt.moveWordLeft" | "tui.prompt.moveWordRight"
            if app.composer.is_empty() && app.branch_position().is_some() =>
        {
            Action::SwitchBranch(if command == "tui.prompt.moveWordLeft" {
                -1
            } else {
                1
            })
        }
        "tui.prompt.moveWordLeft" => Action::Edit(EditOp::WordLeft),
        "tui.prompt.moveWordRight" => Action::Edit(EditOp::WordRight),
        "tui.prompt.deleteWordBefore" => Action::Edit(EditOp::DeleteWordBefore),
        "tui.prompt.deleteToLineStart" => Action::Edit(EditOp::DeleteToLineStart),
        "tui.prompt.undo" => Action::Edit(EditOp::Undo),
        "tui.prompt.redo" => Action::Edit(EditOp::Redo),
        // Not-yet-wired bindings (review/approval/pickers/etc.): fall back to
        // raw key handling so the composer still receives the keystroke.
        _ => raw_key_to_action(app, key),
    }
}

/// Lines one PgUp/PgDn moves the review pane's diff scroll (`/review`, #2218).
/// Fixed rather than viewport-derived: the resolver has no frame size, and a
/// constant page keeps the key-to-action mapping pure and unit-testable.
const REVIEW_SCROLL_PAGE: i32 = 10;

/// Lines one PgUp/PgDn scrolls the approval modal's detail body. A comfortable
/// page that keeps a couple of lines of overlap with the previous window on a
/// large diff, mirroring the review pane's fixed page.
const DETAIL_SCROLL_PAGE: i32 = 10;

fn transcript_page_lines(app: &App) -> i32 {
    (app.visible_turns as i32 / 2).max(1)
}

/// Resolve a key while a modal (approval) or overlay (picker) owns focus.
/// Arrows move the selection, Enter confirms, Esc dismisses; Ctrl+C still quits.
/// For a picker overlay, printable chars + backspace edit the filter query.
fn resolve_modal_key(app: &App, resolver: &mut ChordResolver<'_>, key: KeyEvent) -> Action {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    if ctrl && matches!(key.code, KeyCode::Char('c')) {
        return Action::Quit;
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::PlanWorkspace {
        let Some(workspace) = app.plan_workspace.as_ref() else {
            return Action::ModalDismiss;
        };
        if workspace.comment_draft.is_some() {
            return match key.code {
                KeyCode::Enter => Action::PlanSubmitComment,
                KeyCode::Esc => Action::PlanCancelComment,
                KeyCode::Backspace => Action::PlanCommentBackspace,
                KeyCode::Char(c) if !ctrl && !alt => Action::PlanCommentInsert(c),
                _ => Action::Ignore,
            };
        }
        if key.code == KeyCode::Tab {
            return Action::PlanCycleTab(1);
        }
        if key.code == KeyCode::BackTab {
            return Action::PlanCycleTab(-1);
        }
        if ctrl && key.code == KeyCode::Char('s') {
            return Action::PlanSave;
        }
        if ctrl && key.code == KeyCode::Char('g') {
            return Action::PlanLaunchEditor;
        }
        return match workspace.tab {
            crate::core::PlanWorkspaceTab::Edit => match key.code {
                KeyCode::Esc => Action::ModalDismiss,
                KeyCode::Backspace => Action::PlanEdit(EditOp::Backspace),
                KeyCode::Delete => Action::PlanEdit(EditOp::Delete),
                KeyCode::Enter => Action::PlanEdit(EditOp::Newline),
                KeyCode::Left => Action::PlanEdit(EditOp::Left),
                KeyCode::Right => Action::PlanEdit(EditOp::Right),
                KeyCode::Up => Action::PlanEdit(EditOp::Up),
                KeyCode::Down => Action::PlanEdit(EditOp::Down),
                KeyCode::Home => Action::PlanEdit(EditOp::Home),
                KeyCode::End => Action::PlanEdit(EditOp::End),
                KeyCode::Char('z') if ctrl => Action::PlanEdit(EditOp::Undo),
                KeyCode::Char('y') if ctrl => Action::PlanEdit(EditOp::Redo),
                KeyCode::Char(c) if !ctrl && !alt => Action::PlanInsert(c),
                _ => Action::Ignore,
            },
            crate::core::PlanWorkspaceTab::Preview => match key.code {
                KeyCode::Up => Action::PlanScroll(-1),
                KeyCode::Down => Action::PlanScroll(1),
                KeyCode::PageUp => Action::PlanScroll(-10),
                KeyCode::PageDown => Action::PlanScroll(10),
                KeyCode::Char('a') if !ctrl && !alt => Action::PlanApprove,
                KeyCode::Esc | KeyCode::Char('q') => Action::ModalDismiss,
                _ => Action::Ignore,
            },
            crate::core::PlanWorkspaceTab::Comments => match key.code {
                KeyCode::Up => Action::PlanMoveComment(-1),
                KeyCode::Down => Action::PlanMoveComment(1),
                KeyCode::Char('c') if !ctrl && !alt => Action::PlanBeginComment,
                KeyCode::Char('r') if !ctrl && !alt => Action::PlanReopenComment,
                KeyCode::Char('s') if !ctrl && !alt => Action::PlanSubmitCommentsToAgent,
                KeyCode::Char('a') if !ctrl && !alt => Action::PlanApprove,
                KeyCode::Esc | KeyCode::Char('q') => Action::ModalDismiss,
                _ => Action::Ignore,
            },
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::TranscriptSearch {
        return match key.code {
            KeyCode::Up => Action::TranscriptSearchMove(-1),
            KeyCode::Down => Action::TranscriptSearchMove(1),
            KeyCode::Enter => Action::TranscriptSearchJump,
            KeyCode::Esc => Action::ModalDismiss,
            KeyCode::Backspace => Action::TranscriptSearchQueryBackspace,
            KeyCode::Char(c) if !ctrl && !alt => Action::TranscriptSearchQueryChar(c),
            _ => Action::Ignore,
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::PromptHistorySearch {
        // Ctrl+R reverse search (#4051): type to filter, Up/Down select, Enter
        // fills the composer with the selection, Esc closes.
        return match key.code {
            KeyCode::Up => Action::PromptHistorySearchMove(-1),
            KeyCode::Down => Action::PromptHistorySearchMove(1),
            KeyCode::Enter => Action::PromptHistorySearchAccept,
            KeyCode::Esc => Action::ModalDismiss,
            KeyCode::Backspace => Action::PromptHistorySearchQueryBackspace,
            KeyCode::Char(c) if !ctrl && !alt => Action::PromptHistorySearchQueryChar(c),
            _ => Action::Ignore,
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::SetupGuide {
        return match key.code {
            KeyCode::Char('p' | 'P') if !ctrl && !alt => Action::OpenPrivacySettings,
            KeyCode::Char('k' | 'K')
                if !ctrl && !alt && app.setup_guide.missing_key_provider().is_some() =>
            {
                Action::StartSetupKeyEntry
            }
            KeyCode::Esc if !ctrl && !alt => Action::ModalDismiss,
            _ => raw_key_to_action(app, key),
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::Review {
        // The review pane's affordances (see `render_review` + the overlay's
        // hint footer): ←/→ move the file focus, ↑/↓ move the hunk focus,
        // Space toggles the focused hunk's discard mark, `a` clears all marks,
        // `s` toggles the syntax-aware structural diff overlay, Enter applies
        // decisions, PgUp/PgDn scroll the diff body, Esc/q close.
        return match key.code {
            KeyCode::Left | KeyCode::BackTab => Action::ReviewMoveFile(-1),
            KeyCode::Right | KeyCode::Tab => Action::ReviewMoveFile(1),
            KeyCode::Up => Action::ReviewMoveHunk(-1),
            KeyCode::Down => Action::ReviewMoveHunk(1),
            KeyCode::PageUp => Action::ReviewScroll(-REVIEW_SCROLL_PAGE),
            KeyCode::PageDown => Action::ReviewScroll(REVIEW_SCROLL_PAGE),
            KeyCode::Char(' ') if !ctrl && !alt => Action::ReviewToggleHunk,
            KeyCode::Char('a') if !ctrl && !alt => Action::ReviewAcceptAll,
            KeyCode::Char('s') if !ctrl && !alt => Action::ReviewToggleStructural,
            KeyCode::Enter => Action::ReviewApply,
            KeyCode::Esc | KeyCode::Char('q') => Action::ModalDismiss,
            _ => Action::Ignore,
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::SupportReport {
        // `/report`: typing edits the focused field, Tab switches fields,
        // Ctrl+T attaches the transcript, Ctrl+P previews it, Ctrl+D shows what
        // else is sent, Enter sends,
        // Esc cancels. While the preview is open, arrows scroll and Esc or
        // Ctrl+P returns to the form.
        use super::SupportReportKey as Key;
        let previewing = app.overlay_data.support_report.preview_scroll.is_some();
        return match key.code {
            KeyCode::Char('p') if ctrl => Action::SupportReport(Key::TogglePreview),
            KeyCode::Esc if previewing => Action::SupportReport(Key::TogglePreview),
            KeyCode::Up if previewing => Action::SupportReport(Key::Scroll(-1)),
            KeyCode::Down if previewing => Action::SupportReport(Key::Scroll(1)),
            KeyCode::PageUp if previewing => Action::SupportReport(Key::Scroll(-10)),
            KeyCode::PageDown if previewing => Action::SupportReport(Key::Scroll(10)),
            _ if previewing => Action::Ignore,
            KeyCode::Esc => Action::ModalDismiss,
            KeyCode::Enter => Action::SupportReportSave,
            KeyCode::Tab | KeyCode::BackTab | KeyCode::Up | KeyCode::Down => {
                Action::SupportReport(Key::NextField)
            }
            KeyCode::Char('t') if ctrl => Action::SupportReport(Key::ToggleTranscript),
            KeyCode::Char('d') if ctrl => Action::SupportReport(Key::ToggleDetails),
            KeyCode::Backspace => Action::SupportReport(Key::Backspace),
            KeyCode::Char(c) if !ctrl && !alt => Action::SupportReport(Key::Insert(c)),
            _ => Action::Ignore,
        };
    }
    if app.approval.is_none() && app.ui.overlay() == Overlay::Settings {
        // While editing a free-text field the buffer owns typing; otherwise
        // ↑/↓ move rows, Space/Enter toggle a bool, ←/→ change an enum/number,
        // Enter edits a text field / opens a sub-picker, Esc/q close.
        if app.overlay_data.settings.is_editing() {
            return match key.code {
                KeyCode::Enter => Action::SettingsCommitEdit,
                KeyCode::Esc => Action::SettingsCancelEdit,
                KeyCode::Backspace => Action::SettingsBackspace,
                KeyCode::Char(c) if !ctrl && !alt => Action::SettingsEditChar(c),
                _ => Action::Ignore,
            };
        }
        // Space/Enter act as the row's *primary* action: toggle a boolean in
        // place, else (Enter) open the sub-picker / text editor for the row.
        let focused_is_bool = app.overlay_data.settings.focused_bool().is_some();
        return match key.code {
            KeyCode::Up => Action::SettingsMove(-1),
            KeyCode::Down => Action::SettingsMove(1),
            KeyCode::Left | KeyCode::BackTab => Action::SettingsAdjust(-1),
            KeyCode::Right | KeyCode::Tab => Action::SettingsAdjust(1),
            KeyCode::Char(' ') if !ctrl && !alt => {
                if focused_is_bool {
                    Action::SettingsToggle
                } else {
                    Action::SettingsAdjust(1)
                }
            }
            KeyCode::Enter => {
                if focused_is_bool {
                    Action::SettingsToggle
                } else {
                    Action::SettingsActivate
                }
            }
            KeyCode::Esc | KeyCode::Char('q') => Action::ModalDismiss,
            _ => Action::Ignore,
        };
    }
    match key.code {
        KeyCode::Up => Action::ModalUp,
        KeyCode::Down => Action::ModalDown,
        // Spend and project-access cards hold Enter over a draft: the prompt
        // is neither sent past the card nor spent as its answer.
        KeyCode::Enter
            if app.approval.as_ref().is_some_and(|pending| {
                matches!(
                    pending.request.request_id.as_str(),
                    burin_tui_render::STOP_CARD_REQUEST_ID
                        | crate::core::app::project_permissions::PROJECT_PERMISSIONS_REQUEST
                        | crate::core::app::folder_consent::FOLDER_CONSENT_REQUEST
                ) && !pending.owns_navigation(&app.composer)
            }) =>
        {
            Action::Ignore
        }
        KeyCode::Enter => Action::ModalConfirm,
        KeyCode::Esc => Action::ModalDismiss,
        KeyCode::Char('q')
            if app.approval.is_none()
                && app.picker.is_none()
                && app.model_picker.is_none()
                && !ctrl =>
        {
            Action::ModalDismiss
        }
        // The transcript stays readable while approval is open. The card has
        // Ctrl+PgUp/PgDn for its own detail body; ↑/↓ select its options.
        KeyCode::PageUp if app.approval.is_some() && ctrl => {
            Action::ApprovalScrollDetail(-DETAIL_SCROLL_PAGE)
        }
        KeyCode::PageDown if app.approval.is_some() && ctrl => {
            Action::ApprovalScrollDetail(DETAIL_SCROLL_PAGE)
        }
        KeyCode::PageUp if app.approval.is_some() => Action::Scroll(-transcript_page_lines(app)),
        KeyCode::PageDown if app.approval.is_some() => Action::Scroll(transcript_page_lines(app)),
        KeyCode::PageUp | KeyCode::PageDown => Action::ModalPage(key.code == KeyCode::PageDown),
        KeyCode::Tab
            if app
                .approval
                .as_ref()
                .and_then(|pending| pending.request.tool_description.as_deref())
                .is_some_and(|description| !description.is_empty()) =>
        {
            Action::ApprovalToggleDescription
        }
        KeyCode::Left
            if app
                .model_picker
                .as_ref()
                .is_some_and(|picker| picker.is_family_open()) =>
        {
            Action::ModelPickerLeft
        }
        KeyCode::Right
            if app
                .model_picker
                .as_ref()
                .is_some_and(|picker| picker.is_family_open()) =>
        {
            Action::ModelPickerRight
        }
        KeyCode::Backspace
            if app
                .model_picker
                .as_ref()
                .is_some_and(|picker| picker.is_family_open()) =>
        {
            Action::ModalDismiss
        }
        // Back-one-level in a sub-picker (e.g. the model picker opened from
        // Settings): ← or Backspace with an empty query steps back to the
        // parent overlay without changing the value. With a non-empty query,
        // Backspace still edits the filter (below) and ← is inert.
        KeyCode::Left
            if app.picker.as_ref().is_some_and(|p| p.query().is_empty())
                && app.overlay_return.is_some() =>
        {
            Action::ModalDismiss
        }
        KeyCode::Backspace
            if app.picker.as_ref().is_some_and(|p| p.query().is_empty())
                && app.overlay_return.is_some() =>
        {
            Action::ModalDismiss
        }
        KeyCode::Backspace if app.picker.is_some() => Action::PickerQueryBackspace,
        KeyCode::Backspace if app.model_picker.is_some() => Action::PickerQueryBackspace,
        // A picker overlay treats printable chars as filter input.
        KeyCode::Char(c) if app.picker.is_some() && !ctrl => Action::PickerQueryChar(c),
        KeyCode::Char(c)
            if app
                .model_picker
                .as_ref()
                .is_some_and(|picker| !picker.is_family_open())
                && !ctrl =>
        {
            Action::PickerQueryChar(c)
        }
        // Approval decisions claim only the modified accelerators the card
        // actually advertises. Every other key continues through the normal
        // composer resolver so text started while the card is pending remains
        // fully editable rather than accepting insertion while swallowing
        // deletion and cursor movement.
        KeyCode::Char(c) if ctrl && !alt && approval_has_accelerator(app, c) => {
            Action::ApprovalAccelerator(c)
        }
        _ if app.approval.is_some() => resolve_unmodal_key(app, resolver, key),
        _ => Action::Ignore,
    }
}

fn approval_has_accelerator(app: &App, key: char) -> bool {
    app.approval.as_ref().is_some_and(|pending| {
        pending.request.options.iter().any(|option| {
            option
                .accelerator
                .is_some_and(|accelerator| accelerator.eq_ignore_ascii_case(&key))
        })
    })
}

fn resolve_composer_menu_key(app: &App, key: KeyEvent) -> Option<Action> {
    app.composer_menu.as_ref()?;
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    if ctrl && matches!(key.code, KeyCode::Char('c')) {
        return Some(Action::Quit);
    }
    match key.code {
        KeyCode::Up => Some(Action::ComposerMenuUp),
        KeyCode::Down => Some(Action::ComposerMenuDown),
        KeyCode::Tab if !key.modifiers.contains(KeyModifiers::SHIFT) => {
            Some(Action::ComposerMenuConfirm)
        }
        KeyCode::Enter => {
            if slash_menu_enter_should_submit(app) {
                Some(Action::Submit)
            } else {
                Some(Action::ComposerMenuConfirm)
            }
        }
        _ => None,
    }
}

fn slash_menu_enter_should_submit(app: &App) -> bool {
    let Some(menu) = app.composer_menu.as_ref() else {
        return false;
    };
    if menu.kind != ComposerMenuKind::SlashCommand {
        return false;
    }
    let Some(query) = app.composer.slash_query() else {
        return false;
    };
    menu.picker
        .selected()
        .map(|item| item.id == query)
        .unwrap_or(false)
}

/// Interpret a key that resolved to no command: the composer-edit + submit +
/// quit-affordance path. This is the default text-entry behavior.
fn raw_key_to_action(app: &App, key: KeyEvent) -> Action {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let shift = key.modifiers.contains(KeyModifiers::SHIFT);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    match key.code {
        KeyCode::Char(c) if alt && matches!(c, '1' | '2' | '3') => {
            Action::AcceptFollowUp((c as usize) - ('1' as usize))
        }
        KeyCode::Char('p') if ctrl && image::images_need_another_model(app) => {
            Action::SwitchToImageModel
        }
        // Shift/Alt+Enter inserts a newline (multiline composer); a bare Enter
        // submits. Mirrors the TS prompt-input's soft-newline affordance.
        KeyCode::Enter if shift || alt => Action::Edit(EditOp::Newline),
        KeyCode::Enter => Action::Submit,
        KeyCode::Backspace => Action::Edit(EditOp::Backspace),
        KeyCode::Delete => Action::Edit(EditOp::Delete),
        KeyCode::Left => Action::Edit(EditOp::Left),
        KeyCode::Right => Action::Edit(EditOp::Right),
        // Prompt-history recall (#4051): when the composer is empty or the
        // caret is on the first/last row, Up/Down step through history (shell
        // semantics). Otherwise they move the caret within a multiline draft.
        KeyCode::Up if composer_at_first_row(app) => Action::HistoryRecallPrev,
        KeyCode::Down if composer_at_last_row(app) => Action::HistoryRecallNext,
        KeyCode::Up => Action::Edit(EditOp::Up),
        KeyCode::Down => Action::Edit(EditOp::Down),
        KeyCode::Home => Action::Edit(EditOp::Home),
        KeyCode::End => Action::Edit(EditOp::End),
        KeyCode::Char(c) if !ctrl && !alt => Action::Insert(c),
        _ => Action::Ignore,
    }
}

/// True when Up should recall history: the composer is empty or the caret sits
/// on the first buffer row (so there is no earlier row to move up into).
fn composer_at_first_row(app: &App) -> bool {
    app.composer.is_empty() || app.composer.cursor().0 == 0
}

/// True when Down should recall history: the composer is empty or the caret
/// sits on the last buffer row.
fn composer_at_last_row(app: &App) -> bool {
    if app.composer.is_empty() {
        return true;
    }
    let last_row = app.composer.lines().len().saturating_sub(1);
    app.composer.cursor().0 == last_row
}

/// Apply a resolved composer [`EditOp`] to the app's composer.
fn apply_edit(app: &mut App, op: EditOp) {
    let c = &mut app.composer;
    match op {
        EditOp::Backspace => c.backspace(),
        EditOp::Delete => c.delete(),
        EditOp::Newline => c.newline(),
        EditOp::Left => c.move_left(),
        EditOp::Right => c.move_right(),
        EditOp::Up => c.move_up(),
        EditOp::Down => c.move_down(),
        EditOp::Home => c.move_home(),
        EditOp::End => c.move_end(),
        EditOp::WordLeft => c.move_word_left(),
        EditOp::WordRight => c.move_word_right(),
        EditOp::DeleteWordBefore => c.delete_word_before(),
        EditOp::DeleteToLineStart => c.delete_to_line_start(),
        EditOp::Undo => c.undo(),
        EditOp::Redo => c.redo(),
    }
}

/// Cycle the agent mode forward (agent → plan → ask → architect → agent).
pub(super) fn cycle_mode(app: &mut App) {
    let next = match app.runtime.mode() {
        AgentMode::Agent => AgentMode::Plan,
        AgentMode::Plan => AgentMode::Ask,
        AgentMode::Ask => AgentMode::Architect,
        AgentMode::Architect => AgentMode::Agent,
    };
    app.runtime.set_mode(next);
    app.set_ui_notice(Some(format!("Mode set to {}.", next.as_str())));
}

/// Apply an [`Action`] to the app, sending a `session/prompt` through
/// `transport` on submit. Returns the prompt id when a turn was launched.
///
/// Submit is suppressed while a turn is already active (single in-flight turn,
/// matching the TS loop) or when the composer is empty / there is no session.
pub fn apply_action(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    action: Action,
) -> Result<()> {
    if app.ui.overlay() == Overlay::SetupGuide
        && matches!(
            &action,
            Action::Insert(_) | Action::Paste(_) | Action::PasteImage
        )
    {
        app.close_overlay();
    }

    if !matches!(
        action,
        Action::EscapeIdle | Action::DismissFollowUps | Action::CancelTurn
    ) {
        app.reset_escape_chord();
    }

    match action {
        Action::Insert(c) => {
            app.clear_follow_up_suggestions();
            // Typing fresh text ends any Up/Down recall: the edited buffer
            // becomes the new live draft.
            app.reset_history_recall();
            app.composer.insert_char(c);
            refresh_composer_menu(app);
            app.clear_notices();
        }
        Action::Edit(op) => {
            apply_edit(app, op);
            refresh_composer_menu(app);
        }
        Action::Paste(text) => {
            if app.pending_credential_entry.is_some() {
                private_input::record_paste(app, &text);
                app.composer.insert_plain_str(&text);
                return Ok(());
            }
            if app.ui.overlay() == Overlay::PlanWorkspace {
                if let Some(workspace) = app.plan_workspace.as_mut() {
                    if workspace.comment_draft.is_some() {
                        if let Some(draft) = workspace.comment_draft.as_mut() {
                            draft.insert_str(&text);
                        }
                    } else if workspace.tab == crate::core::PlanWorkspaceTab::Edit {
                        workspace.editor.insert_str(&text);
                        workspace.mark_edited();
                    }
                }
                return Ok(());
            }
            app.clear_follow_up_suggestions();
            app.reset_history_recall();
            let threshold = large_paste_threshold_lines();
            app.composer.insert_str_with_threshold(&text, threshold);
            refresh_composer_menu(app);
            app.clear_notices();
        }
        Action::PasteImage => {
            app.refresh_selected_model_image_support(transport);
            image::attach_clipboard_image(app, transport);
            refresh_composer_menu(app);
        }
        Action::SwitchToImageModel => image::switch_to_image_model(app, transport),
        Action::PastePrivateInput => {
            if app.pending_credential_entry.is_some() {
                match arboard::Clipboard::new().and_then(|mut clipboard| clipboard.get_text()) {
                    Ok(text) => {
                        private_input::record_paste(app, &text);
                        app.composer.insert_plain_str(&text);
                    }
                    Err(_) => app.set_ui_notice(Some(
                        "Could not read the clipboard. You can still paste through your terminal."
                            .into(),
                    )),
                }
            }
        }
        Action::ToggleInputClipboard => {
            if let Some(crate::core::app::PendingCredentialEntry {
                target:
                    crate::core::app::PendingCredentialTarget::SessionInput {
                        erase_clipboard, ..
                    },
            }) = app.pending_credential_entry.as_mut()
            {
                *erase_clipboard = !*erase_clipboard;
                let checked = if *erase_clipboard { "x" } else { " " };
                app.set_ui_notice_sticky(Some(format!("[{checked}] Erase clipboard after adding, Ctrl+G to change, Enter to add, Esc to cancel")));
            }
        }
        Action::ClearComposer => {
            app.composer.clear();
            app.composer_menu = None;
            app.clear_notices();
        }
        Action::DismissFollowUps => {
            app.dismiss_follow_up_suggestions();
            app.clear_notices();
            app.note_escape(std::time::Instant::now());
        }
        Action::EscapeIdle => {
            if app.note_escape(std::time::Instant::now()) {
                app.open_rewind_picker();
            }
        }
        Action::SwitchBranch(step) => {
            if let Err(error) = app.switch_branch(transport, step) {
                app.set_ui_notice(Some(error));
            }
        }
        Action::AcceptFollowUp(index) => {
            app.accept_follow_up_suggestion(index);
        }
        Action::CancelCredentialEntry => {
            if let Some(provider) = app.cancel_credential_entry() {
                app.set_ui_notice(Some(format!("Cancelled credential entry for {provider}.")));
            }
        }
        Action::StartSetupKeyEntry => {
            if let Some(provider) = app.setup_guide.missing_key_provider().map(str::to_string) {
                app.close_overlay();
                app.begin_credential_entry(provider.clone());
                app.set_ui_notice(Some(format!(
                    "Enter your {provider} key in the prompt. Input is hidden. Press Enter to store it or Esc to cancel."
                )));
            }
        }
        Action::CancelTurn => {
            cancel_turn(app, transport)?;
            app.note_escape(std::time::Instant::now());
        }
        Action::CycleMode => cycle_mode(app),
        Action::Scroll(delta) => {
            let max_scroll = app.transcript_cache.viewport_max_scroll();
            let current = app.scroll.min(max_scroll);
            let next = (i32::from(current) + delta).clamp(0, i32::from(max_scroll)) as u16;
            app.scroll = if next == max_scroll {
                FOLLOW_TRANSCRIPT_TAIL
            } else {
                next
            };
        }
        Action::OpenPrivacySettings => app.open_privacy_settings(),
        Action::OpenOverlay(overlay) => app.open_overlay(overlay),
        Action::ToggleDebug => {
            app.ui.toggle_debug();
            let enabled = app.ui.debug_enabled();
            app.open_overlay(Overlay::Debug);
            app.set_ui_notice(Some(format!(
                "Debug surface {}.",
                if enabled { "enabled" } else { "disabled" }
            )));
        }
        Action::CycleTranscriptDensity => {
            let density = app.ui.cycle_density();
            // Persisted immediately rather than at exit: a reader who cycles
            // and then closes the terminal has still expressed a preference.
            // A write failure changes the session but is reported, never
            // swallowed into a success message that would be a lie.
            let persisted = burin_tui_util::tui_preference::persist(density);
            let mut notice = burin_tui_util::localized_format!(
                "Transcript density: {} — {}.",
                density.label(),
                density.description()
            );
            if let Err(error) = persisted {
                notice.push_str(&format!(" Not saved for next time: {error}"));
            }
            app.set_ui_notice(Some(notice));
        }
        Action::OpenTranscriptInEditor => {
            match crate::commands::tool_calls::open_transcript_in_editor(&app.timeline) {
                Ok(path) => app.set_ui_notice(Some(format!(
                    "Transcript opened in your editor: {}",
                    path.display()
                ))),
                Err(message) => app.set_ui_notice_sticky(Some(message)),
            }
        }
        Action::CopyLastAssistantMessage => {
            match copy_assistant_message_to_clipboard(&app.timeline, None) {
                Ok(outcome) => app.set_ui_notice(Some(format!(
                    "Copied {} from assistant message {}.",
                    format_bytes(outcome.bytes as u64),
                    outcome.message_id
                ))),
                Err(message) => app.set_ui_notice_sticky(Some(message)),
            }
        }
        Action::Quit => app.request_quit(transport),
        Action::Ignore => {}
        Action::Submit => {
            let delivering_to_turn = app.is_turn_active() || app.prompt_deliveries.has_live();
            if let Err(error) = submit_prompt(app, transport) {
                if !delivering_to_turn {
                    return Err(error);
                }
                app.timeline
                    .push_error_notice(burin_tui_util::localized_format!(
                        "Your message was not delivered: {reason}",
                        reason = error
                    ));
            }
        }
        Action::LaunchEditor => {
            app.clear_follow_up_suggestions();
            launch_external_editor(app)?;
            refresh_composer_menu(app);
        }
        // ---- Modal / overlay -------------------------------------------------
        Action::ModalUp => {
            if let Some(pending) = app.approval.as_mut() {
                pending.state.move_up();
            } else if let Some(picker) = app.model_picker.as_mut() {
                picker.move_up();
            } else if let Some(picker) = app.picker.as_mut() {
                picker.move_up();
            }
        }
        Action::ModalDown => {
            if let Some(pending) = app.approval.as_mut() {
                pending.state.move_down(pending.request.options.len());
            } else if let Some(picker) = app.model_picker.as_mut() {
                picker.move_down();
            } else if let Some(picker) = app.picker.as_mut() {
                picker.move_down();
            }
        }
        Action::ModalPage(down) => modal::page_list(app, down),
        Action::ModelPickerLeft => {
            if let Some(picker) = app.model_picker.as_mut() {
                if picker.selected_column() == 0 {
                    picker.back();
                } else {
                    picker.move_left();
                }
            }
        }
        Action::ModelPickerRight => {
            if let Some(picker) = app.model_picker.as_mut() {
                picker.move_right();
            }
        }
        Action::ModalConfirm => confirm_modal(app, transport)?,
        Action::ModalDismiss => dismiss_modal(app, transport)?,
        Action::ApprovalAccelerator(key) => approval_accelerator(app, transport, key)?,
        Action::ApprovalScrollDetail(delta) => {
            if let Some(pending) = app.approval.as_mut() {
                pending.state.scroll_rendered_detail_by(delta);
            }
        }
        Action::ApprovalToggleDescription => {
            if let Some(pending) = app.approval.as_mut() {
                pending.state.toggle_description();
            }
        }
        Action::PickerQueryChar(c) => {
            if let Some(picker) = app.model_picker.as_mut() {
                picker.landing_mut().push_query_char(c);
            } else if let Some(picker) = app.picker.as_mut() {
                picker.push_query_char(c);
            }
        }
        Action::PickerQueryBackspace => {
            if let Some(picker) = app.model_picker.as_mut() {
                picker.landing_mut().backspace_query();
            } else if let Some(picker) = app.picker.as_mut() {
                picker.backspace_query();
            }
        }
        Action::TranscriptSearchQueryChar(c) => {
            app.overlay_data.transcript_search.query.push(c);
            app.overlay_data.transcript_search.selected = 0;
        }
        Action::TranscriptSearchQueryBackspace => {
            app.overlay_data.transcript_search.query.pop();
            app.overlay_data.transcript_search.selected = 0;
        }
        Action::TranscriptSearchMove(delta) => move_transcript_search_selection(app, delta),
        Action::TranscriptSearchJump => jump_to_transcript_search_selection(app),
        // ---- Prompt input history (#4051) -----------------------------------
        Action::HistoryRecallPrev => {
            app.history_recall_prev();
            refresh_composer_menu(app);
        }
        Action::HistoryRecallNext => {
            app.history_recall_next();
            refresh_composer_menu(app);
        }
        Action::PromptHistorySearchQueryChar(c) => {
            app.overlay_data.prompt_history_search.query.push(c);
            app.overlay_data.prompt_history_search.selected = 0;
        }
        Action::PromptHistorySearchQueryBackspace => {
            app.overlay_data.prompt_history_search.query.pop();
            app.overlay_data.prompt_history_search.selected = 0;
        }
        Action::PromptHistorySearchMove(delta) => move_prompt_history_selection(app, delta),
        Action::PromptHistorySearchAccept => accept_prompt_history_selection(app),
        Action::SupportReport(key) => app.overlay_data.support_report.apply_key(key),
        Action::SupportReportSave => super::support_report::save_support_report(app),
        // ---- Review pane (`/review`, #2218) ---------------------------------
        // The marks are store-local viewing state rendered live in the pane,
        // so no notices: the ↩ markers are the feedback.
        Action::ReviewMoveFile(delta) => app.overlay_data.review.move_file(delta),
        Action::ReviewMoveHunk(delta) => app.overlay_data.review.move_hunk(delta),
        Action::ReviewScroll(delta) => app.overlay_data.review.scroll_by(delta),
        Action::ReviewToggleHunk => {
            app.overlay_data.review.toggle_focused_hunk();
        }
        Action::ReviewAcceptAll => app.overlay_data.review.accept_all(),
        Action::ReviewToggleStructural => {
            let on = app.overlay_data.review.toggle_structural();
            app.set_ui_notice(Some(format!(
                "Structural diff overlay {}.",
                if on { "on" } else { "off" }
            )));
        }
        Action::ReviewApply => {
            let mode = app.fs_apply_mode;
            let notice =
                apply_review_decisions(app, transport, mode).map_err(anyhow::Error::msg)?;
            app.set_ui_notice(Some(notice));
        }
        // ---- Settings overlay -----------------------------------------------
        Action::SettingsMove(delta) => app.overlay_data.settings.move_cursor(delta),
        Action::SettingsAdjust(delta) => apply_settings_adjust(app, delta),
        Action::SettingsActivate => apply_settings_activate(app),
        Action::SettingsToggle => apply_settings_toggle(app),
        Action::SettingsEditChar(c) => app.overlay_data.settings.edit_char(c),
        Action::SettingsBackspace => app.overlay_data.settings.edit_backspace(),
        Action::SettingsCommitEdit => {
            let id = app.overlay_data.settings.focused_id();
            if let Some(surface) = app.overlay_data.settings.commit_edit() {
                if let Some(id) = id {
                    debug_assert_eq!(surface, id.surface());
                    persist_settings_field(app, id);
                }
            }
        }
        Action::SettingsCancelEdit => app.overlay_data.settings.cancel_edit(),
        // ---- Collaborative plan workspace ---------------------------------
        Action::PlanCycleTab(delta) => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                workspace.tab = workspace.tab.cycle(delta);
            }
        }
        Action::PlanInsert(c) => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                workspace.editor.insert_char(c);
                workspace.mark_edited();
            }
        }
        Action::PlanEdit(op) => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                if plan_workspace::apply_edit(&mut workspace.editor, op) {
                    workspace.mark_edited();
                }
            }
        }
        Action::PlanSave => plan_workspace::save_revision(app, transport)?,
        Action::PlanLaunchEditor => plan_workspace::launch_editor(app)?,
        Action::PlanScroll(delta) => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                workspace.preview_scroll = (workspace.preview_scroll as i32 + delta)
                    .max(0)
                    .try_into()
                    .unwrap_or(u16::MAX);
            }
        }
        Action::PlanMoveComment(delta) => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                workspace.move_comment_selection(delta);
            }
        }
        Action::PlanBeginComment => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                if workspace.dirty {
                    app.set_ui_notice_sticky(Some(
                        "Save the plan revision before anchoring a comment.".to_string(),
                    ));
                } else {
                    workspace.comment_draft = Some(burin_tui_render::Composer::new());
                }
            }
        }
        Action::PlanCommentInsert(c) => {
            if let Some(draft) = app
                .plan_workspace
                .as_mut()
                .and_then(|workspace| workspace.comment_draft.as_mut())
            {
                draft.insert_char(c);
            }
        }
        Action::PlanCommentBackspace => {
            if let Some(draft) = app
                .plan_workspace
                .as_mut()
                .and_then(|workspace| workspace.comment_draft.as_mut())
            {
                draft.backspace();
            }
        }
        Action::PlanCancelComment => {
            if let Some(workspace) = app.plan_workspace.as_mut() {
                workspace.comment_draft = None;
            }
        }
        Action::PlanSubmitComment => plan_workspace::submit_comment(app, transport)?,
        Action::PlanReopenComment => plan_workspace::reopen_comment(app, transport)?,
        Action::PlanSubmitCommentsToAgent => {
            plan_workspace::submit_comments_to_agent(app, transport)?;
        }
        Action::PlanApprove => plan_workspace::approve_revision(app, transport)?,
        Action::ComposerMenuUp => {
            if let Some(menu) = app.composer_menu.as_mut() {
                menu.picker.move_up();
            }
        }
        Action::ComposerMenuDown => {
            if let Some(menu) = app.composer_menu.as_mut() {
                menu.picker.move_down();
            }
        }
        Action::ComposerMenuConfirm => {
            confirm_composer_menu(app);
        }
    }
    Ok(())
}

fn large_paste_threshold_lines() -> usize {
    std::env::var("BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES")
        .ok()
        .and_then(|raw| raw.parse::<usize>().ok())
        .filter(|value| *value > 0)
        .unwrap_or(DEFAULT_LARGE_PASTE_THRESHOLD_LINES)
}

fn move_transcript_search_selection(app: &mut App, delta: i32) {
    let results = transcript_search_results(
        &app.project_root,
        app.session_id.as_deref(),
        &app.timeline,
        &app.overlay_data.transcript_search.query,
        TRANSCRIPT_SEARCH_RESULT_LIMIT,
    );
    if results.rows.is_empty() {
        app.overlay_data.transcript_search.selected = 0;
        return;
    }
    let last = results.rows.len() - 1;
    let current = app.overlay_data.transcript_search.selected.min(last) as i32;
    app.overlay_data.transcript_search.selected = (current + delta).clamp(0, last as i32) as usize;
}

fn jump_to_transcript_search_selection(app: &mut App) {
    let results = transcript_search_results(
        &app.project_root,
        app.session_id.as_deref(),
        &app.timeline,
        &app.overlay_data.transcript_search.query,
        TRANSCRIPT_SEARCH_RESULT_LIMIT,
    );
    let Some(row) = results.rows.get(
        app.overlay_data
            .transcript_search
            .selected
            .min(results.rows.len().saturating_sub(1)),
    ) else {
        app.set_status_notice(Some("No transcript search result selected.".to_string()));
        return;
    };
    let needed_turns = visible_turns_needed_to_include_seq(&app.timeline, row.seq);
    app.visible_turns = app.visible_turns.max(needed_turns);
    app.scroll = 0;
    app.close_overlay();
    app.set_status_notice(Some(format!("Jumped to transcript row #{:03}.", row.seq)));
}

fn move_prompt_history_selection(app: &mut App, delta: i32) {
    let pane = &app.overlay_data.prompt_history_search;
    // Snapshot the match count into an owned value so the immutable borrow of
    // `pane` ends before the mutable field write below.
    let match_count = prompt_history_search_results(
        &pane.entries,
        &pane.query,
        PROMPT_HISTORY_SEARCH_RESULT_LIMIT,
    )
    .len();
    let selected = pane.selected;
    let next = if match_count == 0 {
        0
    } else {
        let last = (match_count - 1) as i32;
        (selected.min(match_count - 1) as i32 + delta).clamp(0, last) as usize
    };
    app.overlay_data.prompt_history_search.selected = next;
}

fn accept_prompt_history_selection(app: &mut App) {
    let pane = &app.overlay_data.prompt_history_search;
    let matches = prompt_history_search_results(
        &pane.entries,
        &pane.query,
        PROMPT_HISTORY_SEARCH_RESULT_LIMIT,
    );
    let selected = pane.selected.min(matches.len().saturating_sub(1));
    // Clone the chosen entry into an owned value so all borrows of `app` end
    // before the mutable calls below.
    let chosen = matches.get(selected).map(|entry| (*entry).clone());
    app.close_overlay();
    let Some(entry) = chosen else {
        app.set_status_notice(Some("No prompt-history entry selected.".to_string()));
        return;
    };
    // Fill the composer with the recalled prompt as a fresh live draft.
    app.reset_history_recall();
    app.composer.set_text(&entry);
    refresh_composer_menu(app);
}

fn visible_turns_needed_to_include_seq(
    timeline: &burin_tui_state::TimelineStore,
    seq: u64,
) -> usize {
    let items = timeline.items();
    let Some(target_index) = items.iter().position(|item| item.seq == seq) else {
        return 1;
    };
    let turn_starts = items
        .iter()
        .enumerate()
        .filter_map(|(index, item)| item.starts_turn().then_some(index))
        .collect::<Vec<_>>();
    if turn_starts.is_empty() {
        return items.len().saturating_sub(target_index).max(1);
    }
    let containing_turn = turn_starts
        .iter()
        .rposition(|start| *start <= target_index)
        .unwrap_or(0);
    turn_starts.len().saturating_sub(containing_turn).max(1)
}
