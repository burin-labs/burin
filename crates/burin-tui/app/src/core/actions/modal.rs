use anyhow::Result;
use burin_host_core::first_run::{first_run_answer, FirstRunAnswer};
use burin_tui_engine::AcpClientTransport;
use burin_tui_render::{
    permission_response, ApprovalRequest, ApprovalState, STOP_CARD_RAISE, STOP_CARD_REQUEST_ID,
    STOP_CARD_REVIEW, STOP_CARD_STOP, WORKSPACE_TRUST_REQUEST_ID,
};
use burin_tui_state::{AgentStatus, Overlay};
use burin_tui_util::mcp_config;
use serde_json::json;

use crate::core::app::route_suggestion::{OPEN_MODEL_SETTINGS, USE_SUGGESTED_MODEL};
use crate::core::app::{App, ApprovalReplyKind};
use crate::core::events::{finish_turn, TurnOutcome};
use crate::core::ModelPickerChoice;
use burin_tui_render::approval::MODEL_SUGGESTION_REQUEST;

/// Lowercase the first character, so a registry phrase written as a sentence
/// opener (`Running a command`) reads inside one (`Approved running a
/// command.`). The registry owns the words; this owns only where they sit.
fn lowercase_first(text: &str) -> String {
    let mut out = text.to_string();
    if let Some(first) = out.get_mut(0..1) {
        first.make_ascii_lowercase();
    }
    out
}

fn consent_reply(approved: bool, reason: &str) -> serde_json::Value {
    json!({ "approved": approved, "reason": reason })
}

/// Confirm the highlighted choice in whichever modal/overlay owns focus.
///
/// - **Approval modal:** look up the highlighted option, send its
///   `session/request_permission` reply on the request channel (the canonical
///   ACP `{outcome:selected, optionId}` shape harn pins; see
///   [`permission_response`]), clear the modal, and return the runtime to
///   `Running` so the turn continues.
/// - **Picker overlay:** apply the selection (model swap / session pick) and
///   close the overlay.
pub(in crate::core) fn confirm_modal(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    if app.approval.as_ref().is_some_and(|open| open.is_question()) {
        return app.answer_question(transport);
    }
    if let Some(pending) = app.take_pending_approval() {
        if pending.request.request_id
            == crate::core::app::project_permissions::PROJECT_PERMISSIONS_REQUEST
        {
            let choice = pending
                .state
                .selected_option(&pending.request)
                .map(|option| option.id.as_str())
                .unwrap_or("");
            app.answer_project_permissions(choice);
            return Ok(());
        }
        if pending.request.request_id == crate::core::app::folder_consent::FOLDER_CONSENT_REQUEST {
            let choice = pending
                .state
                .selected_option(&pending.request)
                .map(|option| option.id.clone())
                .unwrap_or_default();
            app.answer_folder_consent(&choice, pending.state.selected());
            return Ok(());
        }
        if pending.request.request_id == MODEL_SUGGESTION_REQUEST {
            let option = pending
                .state
                .selected_option(&pending.request)
                .map(|option| option.id.as_str());
            if option == Some(OPEN_MODEL_SETTINGS) {
                app.model_suggestion = None;
                app.open_privacy_settings();
                return Ok(());
            }
            // Keys typed during the reconnect land after this card opens, so an
            // Enter meant to send the message answers it. Send the message too
            // once the choice makes a model ready; otherwise it stays in the box.
            let draft = (!app.composer.is_empty()).then(|| app.composer.text());
            let selected = option == Some(USE_SUGGESTED_MODEL);
            if let Some(route) = app.model_suggestion.take() {
                if selected {
                    if app.configured_hosted_provider_ids() != app.model_suggestion_providers {
                        app.model_suggestion = Some(route);
                        app.offer_model_suggestion();
                        app.set_ui_notice_sticky(Some(
                            "Configured providers changed. Review the updated disclosure."
                                .to_string(),
                        ));
                        return Ok(());
                    }
                    use burin_tui_util::privacy_profile::{
                        self, InferenceReach, PrivacyProfileEdit,
                    };
                    if privacy_profile::record_disclosed_providers(
                        app.settings_config_path.as_deref(),
                        app.model_suggestion_providers.clone(),
                    )
                    .is_err()
                    {
                        app.set_ui_notice_sticky(Some(
                            "Could not save the provider disclosure.".to_string(),
                        ));
                        return Ok(());
                    }
                    let reach = app
                        .settings_config_path
                        .as_deref()
                        .map(privacy_profile::load_from_path)
                        .unwrap_or_else(privacy_profile::load);
                    match reach {
                        Ok(Some(profile))
                            if profile.inference_reach == InferenceReach::AnyHosted =>
                        {
                            let edit = PrivacyProfileEdit::DiscloseHostedProviders(
                                app.model_suggestion_providers.clone(),
                            );
                            let saved = match app.settings_config_path.as_deref() {
                                Some(path) => privacy_profile::update_at_path(path, |profile| {
                                    edit.apply(profile)
                                }),
                                None => privacy_profile::update(|profile| edit.apply(profile)),
                            };
                            if saved.is_err() {
                                app.set_ui_notice_sticky(Some(
                                    "Could not save the provider disclosure.".to_string(),
                                ));
                                return Ok(());
                            }
                            let selector = format!("{}:{}", route.provider, route.model_id);
                            match app.select_model(transport, &selector, &selector) {
                                Ok(_) => app.prompt_held_until_ready = draft,
                                Err(error) => app.set_ui_notice_sticky(Some(error)),
                            }
                        }
                        Ok(_) => {
                            super::settings::request_privacy_edit(
                                app,
                                PrivacyProfileEdit::DiscloseHostedProviders(
                                    app.model_suggestion_providers.clone(),
                                ),
                            );
                            if app.pending_privacy_edit.is_some() {
                                app.model_after_privacy_restart = Some(route);
                                app.prompt_held_until_ready = draft;
                            }
                        }
                        Err(_) => app.set_ui_notice_sticky(Some(
                            "Could not read privacy settings. Model requests stay on this device."
                                .to_string(),
                        )),
                    }
                } else {
                    app.tell_how_to_get_a_working_model();
                }
            }
            return Ok(());
        }
        // The spend-limit stop card (burin#1480) is a client-originated card,
        // not a harn HITL waitpoint — route the choice locally instead of
        // replying over the wire.
        if pending.request.request_id == STOP_CARD_REQUEST_ID {
            let option_id = pending
                .state
                .selected_option(&pending.request)
                .map(|o| o.id.clone())
                .unwrap_or_else(|| STOP_CARD_STOP.to_string());
            handle_stop_card_choice(app, transport, &pending.request, &option_id);
            return Ok(());
        }
        // The session-open workspace-trust card is likewise client-originated.
        if pending.request.request_id == WORKSPACE_TRUST_REQUEST_ID {
            let option = pending
                .state
                .selected_option(&pending.request)
                .map(|option| option.id.as_str())
                .unwrap_or("");
            if option == burin_tui_render::GITHUB_LOGIN_ALLOW
                || option == burin_tui_render::GITHUB_LOGIN_NOT_NOW
            {
                handle_github_login_choice(app, option == burin_tui_render::GITHUB_LOGIN_ALLOW);
                app.offer_model_suggestion();
                return Ok(());
            }
            if option == burin_tui_render::WORKSPACE_TRUST_GRANT
                || option == burin_tui_render::WORKSPACE_TRUST_DECLINE
            {
                handle_workspace_trust_choice(
                    app,
                    option == burin_tui_render::WORKSPACE_TRUST_GRANT,
                    true,
                );
            } else {
                handle_session_open_choice(app, first_run_answer(option), true);
            }
            app.offer_session_open_followups();
            return Ok(());
        }
        let option_id = pending
            .state
            .selected_option(&pending.request)
            .map(|o| o.id.clone());
        match option_id {
            Some(id) => {
                let chosen = pending.request.options.iter().find(|o| o.id == id);
                let granted = chosen.map(|o| o.grants).unwrap_or(false);
                let remember = chosen.map(|o| o.remember).unwrap_or(false);
                // The call only reached this card because the workspace is
                // untrusted, so yes means "trust this folder" and has to be
                // RECORDED before the call is allowed (bc#8953). Allowing it
                // without recording would let this one call through and leave
                // the next one asking again, which is the loop the turn died in.
                //
                // A failed write refuses the call rather than allowing it: the
                // user asked to trust the folder, and letting the command run
                // anyway would grant the effect while dropping the decision.
                if granted && pending.grants_workspace_trust {
                    if let Err(error) = burin_tui_permissions::run_trust(
                        &app.project_root,
                        &burin_tui_permissions::ActionArgs::default(),
                    ) {
                        app.set_ui_notice_sticky(Some(format!(
                            "Could not record trust for {}: {error}. The workspace stays read-only and the call was refused.",
                            app.project_root
                        )));
                        let refusal = burin_tui_protocol::permission_cancelled_outcome();
                        if let Some(reply) = pending.program_reply {
                            let _ = reply.send(
                                crate::commands::run_program::ProgramApprovalDecision::Cancelled,
                            );
                        } else {
                            transport.respond_to_host(
                                pending.wire_id,
                                burin_tui_engine::HostResponse::Ok(refusal),
                            )?;
                        }
                        return Ok(());
                    }
                    app.announce_workspace_trust_state(false);
                }
                // A background program-runner (`/run`) approval replies through
                // its own channel (the runner answers its own engine); the main
                // engine wire is untouched. Otherwise reply on the wire.
                if let Some(reply) = pending.program_reply {
                    let _ = reply.send(
                        crate::commands::run_program::ProgramApprovalDecision::Selected(id.clone()),
                    );
                } else {
                    let response = match pending.reply_kind {
                        ApprovalReplyKind::CommandConsent => consent_reply(
                            granted,
                            if granted {
                                "approved by user"
                            } else {
                                "denied by user"
                            },
                        ),
                        ApprovalReplyKind::AcpPermission => {
                            permission_response(&pending.request, &id)
                                .expect("highlighted option id exists in the request")
                        }
                        ApprovalReplyKind::Question { .. } => {
                            json!(crate::core::question::NO_ANSWER)
                        }
                    };
                    transport.respond_to_host(
                        pending.wire_id,
                        burin_tui_engine::HostResponse::Ok(response),
                    )?;
                }
                // One decision, one card: this yes also answers the command
                // gate the same call reaches next.
                if granted && matches!(pending.reply_kind, ApprovalReplyKind::AcpPermission) {
                    if let (Some(command), Some(call_id)) =
                        (&pending.session_command, &pending.tool_call_id)
                    {
                        app.note_card_approval(call_id, &pending.request.tool_name, command);
                    }
                }
                // A location-bearing choice writes a path-scoped rule into the
                // shared approval store. Legacy/local cards without locations
                // retain their session-scoped tool behavior (burin#1460).
                let mut remembered = false;
                let mut remember_failure = None;
                // A card raised only because the workspace is untrusted is a
                // decision about the FOLDER, and the folder's answer lives in
                // the trust ledger. Writing session tool memory from it would
                // outlive that answer in both directions: a no would go on
                // silently refusing the tool after the person later trusts the
                // folder, and a yes would add a second, invisible grant beside
                // the recorded one. Trust is recorded above; nothing else is
                // remembered here (bc#8953).
                if remember && !pending.grants_workspace_trust {
                    if granted && !pending.request.locations.is_empty() {
                        match burin_tui_permissions::remember_path_approval(
                            &app.project_root,
                            &pending.request.tool_name,
                            &pending.request.locations,
                        ) {
                            Ok(_) => remembered = true,
                            Err(error) => remember_failure = Some(error.to_string()),
                        }
                    } else if granted {
                        app.session_denied_tools.remove(&pending.request.tool_name);
                        // A bare tool name would approve every later command too.
                        match &pending.session_command {
                            Some(command) => {
                                app.remember_session_command(&pending.request.tool_name, command)
                            }
                            None => {
                                app.session_allowed_tools
                                    .insert(pending.request.tool_name.clone());
                            }
                        }
                        remembered = true;
                    } else {
                        app.forget_session_commands(&pending.request.tool_name);
                        app.session_allowed_tools.remove(&pending.request.tool_name);
                        app.session_denied_tools
                            .insert(pending.request.tool_name.clone());
                        remembered = true;
                    }
                }
                // The decision is named in product words rather than by the
                // wire identifier, through the same registry the transcript
                // and the progress line read (bc#8753): `Approved run.` said
                // a token, not a sentence.
                let action = lowercase_first(&burin_tui_state::activity_phrase(
                    &pending.request.tool_name,
                ));
                let message = format!(
                    "{} {}{}{}.",
                    if granted { "Approved" } else { "Denied" },
                    action,
                    if remembered && !pending.request.locations.is_empty() {
                        " (remembered for these paths; use /approvals to review or revoke)"
                    } else if remembered {
                        " (remembered for this session)"
                    } else {
                        ""
                    },
                    remember_failure
                        .as_deref()
                        .map(|error| format!("; could not remember: {error}"))
                        .unwrap_or_default()
                );
                // bc#8751. A plain grant that changed no standing rule is
                // bookkeeping: the result row right under it already says the
                // command ran, so a scrollback row saying it was allowed is
                // the same fact twice. It flashes in the status line and
                // writes no transcript row, which is feedback without residue.
                // Making it merely uncoded would not do that: every other
                // notice setter still pushes a row, so an uncoded one is
                // hidden only at `minimal` density and duplicated everywhere
                // else.
                //
                // Everything else keeps its coded scrollback row, and the
                // density registry's reason still holds for those: a denial
                // has NO result row to imply it, since the work simply did not
                // happen, and a remembered decision or a failed remember
                // changes what future turns may do without asking. Those are
                // not implied by anything adjacent.
                // bc#8751. Put the decision on the row it authorised, not only
                // in a notice beside it. A result row says the work happened;
                // it does not say anyone agreed to it, and at the quietest
                // density the notice beside it is gone. Stamping the row keeps
                // the fact wherever the row is shown, which is what lets the
                // duplicate scrollback row be dropped without losing anything.
                //
                // A denial stamps nothing. There is no authorised run to
                // describe, and `remembered` is set for a remembered DENIAL
                // too, so stamping without this guard would label a refused
                // call as allowed by a standing rule.
                let stamped = if granted {
                    app.timeline.authorize_answered_tool_calls(if remembered {
                        burin_tui_state::ToolAuthorization::StandingRule
                    } else {
                        burin_tui_state::ToolAuthorization::AskedAndApproved
                    })
                } else {
                    0
                };
                // A plain grant whose row now carries the decision is
                // bookkeeping: a scrollback row saying the same thing is the
                // same fact twice. It flashes in the status line and writes no
                // transcript row.
                //
                // Everything else keeps its coded scrollback row. A denial has
                // NO row to stamp, because the work did not happen. A
                // remembered decision changes what future turns may do without
                // asking, and a failed remember says a rule the person asked
                // for is not in force; neither is implied by any single row.
                // A grant that stamped nothing (a client-originated card, or a
                // call whose row is already gone) keeps its row too, because
                // otherwise the decision would be recorded nowhere at all.
                let carried_by_the_row =
                    granted && !remembered && remember_failure.is_none() && stamped > 0;
                if carried_by_the_row {
                    app.set_ui_notice_flash(message);
                } else {
                    app.set_ui_notice_coded(message, burin_tui_state::BURIN_APPROVAL_CODE);
                }
                // bc#8752. Answering by hand is the work the standing rungs
                // remove, so the count of answers is the right trigger for
                // saying they exist. Sticky, so it survives the next frame the
                // continuing turn draws over.
                if let Some(hint) = app.note_approval_answered() {
                    app.set_ui_notice_sticky(Some(hint));
                }
            }
            None => {
                // No options to choose — fall back to a cancelled outcome.
                if let Some(reply) = pending.program_reply {
                    let _ = reply
                        .send(crate::commands::run_program::ProgramApprovalDecision::Cancelled);
                } else {
                    let response = match pending.reply_kind {
                        ApprovalReplyKind::CommandConsent => {
                            consent_reply(false, "cancelled — no options available")
                        }
                        ApprovalReplyKind::AcpPermission => {
                            burin_tui_render::permission_cancelled()
                        }
                        ApprovalReplyKind::Question { .. } => {
                            json!(crate::core::question::NO_ANSWER)
                        }
                    };
                    transport.respond_to_host(
                        pending.wire_id,
                        burin_tui_engine::HostResponse::Ok(response),
                    )?;
                }
            }
        }
        // The turn was paused waiting on us; resume the running indicator.
        if app.is_turn_active() {
            app.runtime.set_status(AgentStatus::Running);
        }
        return Ok(());
    }

    // The model picker may drill into a family without closing. A concrete
    // preset/cell/raw-model choice uses the same guarded apply path below.
    if app.model_picker.is_some() {
        let was_family_open = app
            .model_picker
            .as_ref()
            .is_some_and(|picker| picker.is_family_open());
        let choice = app
            .model_picker
            .as_mut()
            .and_then(|picker| picker.confirm());
        if let Some(choice) = choice {
            apply_model_picker_choice(app, transport, choice)?;
            app.return_or_close_overlay();
        } else if was_family_open {
            app.set_ui_notice_sticky(Some(
                "That model and thinking-time combination is unavailable.".to_string(),
            ));
        }
        return Ok(());
    }

    // Generic picker overlay confirm.
    if let Some(picker) = app.picker.as_ref() {
        let selected = picker
            .selected()
            .map(|item| (item.id.clone(), item.label.clone()));
        let overlay = app.ui.overlay();
        let mut close_overlay = true;
        if let Some((id, label)) = selected {
            match overlay {
                Overlay::ModelPicker => apply_model_selection(app, transport, &id, &label)?,
                Overlay::SessionsPicker => {
                    apply_session_selection(app, transport, &id, &label)?;
                }
                Overlay::RewindPicker => match app.rewind_to(transport, &id) {
                    Ok(scope_picker_open) => close_overlay = !scope_picker_open,
                    Err(error) => app.set_ui_notice_sticky(Some(error)),
                },
                Overlay::RewindScopePicker => {
                    if let Err(error) = app.rewind_with_scope(transport, &id) {
                        app.set_ui_notice_sticky(Some(error));
                    }
                }
                Overlay::McpPicker => {
                    apply_mcp_selection(app, transport)?;
                    close_overlay = false;
                }
                _ => {}
            }
        }
        if close_overlay {
            // Return to the launching overlay (e.g. Settings) when this picker
            // was opened as a sub-overlay; otherwise close to the transcript.
            app.return_or_close_overlay();
        }
    }
    Ok(())
}

/// Resolve an explicit approval accelerator (`Ctrl+Y`/`Ctrl+A`/`Ctrl+N`): find the
/// option whose bound accelerator matches `key` (case-insensitive), highlight
/// it, and confirm — the one-press equivalent of arrowing to that row and
/// pressing Enter. An unclaimed key is a deliberate no-op so a stray keystroke
/// can never approve or deny by accident. Purely generic over the option set:
/// the spend stop card binds no accelerators and is therefore unaffected.
pub(in crate::core) fn approval_accelerator(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    key: char,
) -> Result<()> {
    let index = app.approval.as_ref().and_then(|pending| {
        pending.request.options.iter().position(|option| {
            option
                .accelerator
                .is_some_and(|bound| bound.eq_ignore_ascii_case(&key))
        })
    });
    let Some(index) = index else {
        return Ok(());
    };
    if let Some(pending) = app.approval.as_mut() {
        pending.state = ApprovalState::with_selected(index);
    }
    confirm_modal(app, transport)
}

fn apply_session_selection(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    session_id: &str,
    label: &str,
) -> Result<()> {
    match app.request_session_load(transport, session_id, label) {
        Ok(()) => Ok(()),
        Err(error) => {
            app.set_ui_notice_sticky(Some(error));
            Ok(())
        }
    }
}

fn apply_mcp_selection(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    let Some(entry) = app.selected_mcp_entry() else {
        return Ok(());
    };
    let next_enabled = !entry.enabled;
    let decision = entry.decision(next_enabled);
    match mcp_config::set_user_item_enabled(&decision) {
        Ok(path) => {
            let verb = if next_enabled { "Enabled" } else { "Disabled" };
            app.set_ui_notice(Some(format!(
                "{verb} MCP {} {}.{} in {}.",
                entry.kind,
                entry.server,
                entry.name,
                path.display()
            )));
            if let Err(error) = app.request_mcp_catalog(transport) {
                app.set_ui_notice_sticky(Some(format!(
                    "{verb} MCP {} {}.{}, but refresh failed: {error}",
                    entry.kind, entry.server, entry.name
                )));
            }
        }
        Err(error) => app.set_ui_notice_sticky(Some(error)),
    }
    Ok(())
}

/// Apply a picker model selection to both Harn selection surfaces:
/// ambient env for helpers that resolve on demand, and
/// `session/set_config_option(configId="model")` for the active ACP session.
fn apply_model_selection(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    selector: &str,
    label: &str,
) -> Result<()> {
    // Defend the mid-turn window even when the picker was opened before the turn
    // started: re-pinning the session model + re-budgeting compaction in flight
    // is unsafe. `/model` is already guarded at command entry; this covers the
    // overlay-confirm path.
    if app.turn_in_flight() {
        app.set_ui_notice_sticky(Some(
            "Wait for the active turn to finish before switching the model.".to_string(),
        ));
        return Ok(());
    }
    if let Err(error) = app.select_model(transport, selector, label) {
        app.set_ui_notice_sticky(Some(error));
    }
    Ok(())
}

fn apply_model_picker_choice(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    choice: ModelPickerChoice,
) -> Result<()> {
    if app.turn_in_flight() {
        app.set_ui_notice_sticky(Some(
            "Wait for the active turn to finish before switching the model.".to_string(),
        ));
        return Ok(());
    }
    let result = match choice {
        ModelPickerChoice::Selector { selector, label } => {
            app.select_model(transport, &selector, &label)
        }
        ModelPickerChoice::Policy { selection, label } => {
            app.select_model_policy(transport, &selection, &label)
        }
    };
    if let Err(error) = result {
        app.set_ui_notice_sticky(Some(error));
    }
    Ok(())
}

/// Page the open list. A model family's small grid has no pages.
pub(super) fn page_list(app: &mut App, down: bool) {
    let list = match app.model_picker.as_mut() {
        Some(models) if models.is_family_open() => None,
        Some(models) => Some(models.landing_mut()),
        None => app.picker.as_mut(),
    };
    match list {
        Some(list) if down => list.page_down(),
        Some(list) => list.page_up(),
        None => {}
    }
}

/// Dismiss the active modal/overlay (Esc). An approval dismissal sends the
/// canonical `cancelled` permission outcome so the engine's blocked waiter
/// unblocks (a dropped modal must never hang the turn); an overlay just closes.
pub(in crate::core) fn dismiss_modal(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    if let Some(pending) = app.approval.as_ref() {
        if pending.request.request_id
            == crate::core::app::project_permissions::PROJECT_PERMISSIONS_REQUEST
        {
            app.approval = None;
            app.answer_project_permissions("");
            return Ok(());
        }
        if pending.request.request_id == crate::core::app::folder_consent::FOLDER_CONSENT_REQUEST {
            app.approval = None;
            app.answer_folder_consent("", 0);
            return Ok(());
        }
        if pending.request.request_id == MODEL_SUGGESTION_REQUEST {
            app.approval = None;
            app.model_suggestion = None;
            app.tell_how_to_get_a_working_model();
            return Ok(());
        }
        // Dismissing the spend stop card (Esc) is equivalent to "Stop": the
        // turn is already hard-stopped by harn, so just finalize it locally —
        // there is no wire waitpoint to answer (burin#1480).
        if pending.request.request_id == STOP_CARD_REQUEST_ID {
            let card = pending.request.clone();
            app.approval = None;
            handle_stop_card_choice(app, transport, &card, STOP_CARD_STOP);
            return Ok(());
        }
        // The login question shares the trust card's sentinel. It says Esc denies
        // and asks once, so Esc saves that answer rather than asking next session.
        if pending
            .request
            .options
            .iter()
            .any(|option| option.id == burin_tui_render::GITHUB_LOGIN_ALLOW)
        {
            app.approval = None;
            handle_github_login_choice(app, false);
            app.offer_model_suggestion();
            return Ok(());
        }
        // Esc on the trust card is the read-only answer: the safe one, and the
        // same one its default option carries.
        if pending.request.request_id == WORKSPACE_TRUST_REQUEST_ID {
            app.approval = None;
            handle_session_open_choice(app, FirstRunAnswer::default(), false);
            app.offer_session_open_followups();
            return Ok(());
        }
        // Dismiss = deny. The shared helper answers on the right channel
        // (wire or program-runner) so the engine's blocked waiter unblocks.
        let notice = (!pending.is_question())
            .then(|| format!("Dismissed {} approval.", pending.request.tool_name));
        app.answer_pending_approval_cancelled(transport)?;
        app.set_ui_notice(notice);
        if app.is_turn_active() {
            app.runtime.set_status(AgentStatus::Running);
        }
        return Ok(());
    }
    if app
        .model_picker
        .as_mut()
        .is_some_and(|picker| picker.back())
    {
        return Ok(());
    }
    // Esc on a sub-overlay (e.g. the model picker opened from Settings) steps
    // back one level to its parent without changing the value; Esc on a
    // top-level overlay closes to the transcript.
    app.return_or_close_overlay();
    Ok(())
}

/// Resolve the user's choice on the spend-limit stop card (burin#1480). The
/// turn is already stopped by a session limit, so every branch
/// finalizes the turn locally — no wire reply. "Raise limit" loosens the
/// configured cap and re-arms harn's live `call_budget` so a resubmit has
/// real headroom in the *same* session (burin#1561) — without the re-arm the
/// raised cap would only seed a future engine spawn and the resubmit would
/// re-trip the exhausted ceiling immediately. "Review" opens the session
/// overview.
/// Resolve the session-open workspace-trust card.
///
/// Granting writes through the same owning API `/trust` uses, so there is one
/// path to the ledger and one place the exact-path key is computed. The notice
/// is then read back out of the rebuilt effective policy rather than assumed
/// from the write returning `Ok`: what the user needs to know is whether the
/// agent can write now.
///
/// Declining records nothing. An absent ledger entry and an explicit untrusted
/// one are identical to the evaluator, so writing one would buy only "stop
/// asking" — a decision the user did not make by answering "not now". The
/// question therefore returns next session, and `/trust` remains open all of
/// this one.
/// Apply the session-open card's answer: record trust first, then the
/// destination. Keeping requests on the device matches the running floor and is
/// saved in place; widening it goes through the runtime restart `/settings` uses.
/// `answered` is false for Esc: a dismissed card records nothing and asks
/// again next session; an explicit read-only answer is recorded, as the IDE
/// records it.
fn handle_session_open_choice(app: &mut App, choice: FirstRunAnswer, answered: bool) {
    // A destination-only card (folder already trusted) has no trust answer.
    if burin_tui_permissions::workspace_trust_pending(&app.project_root) {
        handle_workspace_trust_choice(app, choice.trust, answered);
    }
    use burin_tui_util::privacy_profile::{self, InferenceReach, PrivacyProfileEdit};
    let save_local =
        || privacy_profile::update(|profile| profile.inference_reach = InferenceReach::LocalOnly);
    match choice.destination {
        None => {}
        Some(InferenceReach::LocalOnly) if save_local().is_err() => {
            app.set_ui_notice_sticky(Some(
                "Could not save the privacy choice. Model requests stay on this device."
                    .to_string(),
            ));
        }
        Some(InferenceReach::LocalOnly) => {}
        Some(reach) => {
            super::settings::request_privacy_edit(app, PrivacyProfileEdit::Destination(reach))
        }
    }
}

/// Save the answer about the GitHub CLI login. The grant is part of the policy
/// the engine starts with, so allowing it restarts the runtime.
fn handle_github_login_choice(app: &mut App, allowed: bool) {
    use burin_tui_util::github_cli_login::{save, GithubCliLoginDecision};
    let decision = if allowed {
        GithubCliLoginDecision::Allowed
    } else {
        GithubCliLoginDecision::Declined
    };
    if save(decision).is_err() {
        app.set_ui_notice_sticky(Some(
            "Could not save your answer. The agent will not use your GitHub login.".to_string(),
        ));
    } else if allowed && app.restart_harn_supported {
        app.restart_harn_requested = true;
    }
}

fn handle_workspace_trust_choice(app: &mut App, granted: bool, answered: bool) {
    let was_trusted = app.project_programs_allowed();
    if granted || answered {
        let action = if granted { "grant" } else { "revoke" };
        let args = burin_tui_permissions::ActionArgs {
            action: Some(action.to_string()),
            ..Default::default()
        };
        if let Err(error) = burin_tui_permissions::run_trust(&app.project_root, &args) {
            app.set_ui_notice_sticky(Some(format!(
                "Could not record trust for {}: {error}. The workspace stays read-only.",
                app.project_root
            )));
            return;
        }
    }
    let read_only = burin_tui_permissions::workspace_is_untrusted_read_only(&app.project_root);
    app.announce_workspace_trust_state(read_only);
    if !was_trusted {
        let notice = burin_tui_util::lifecycle_hooks::not_run_here_notice_after_trust(
            app.project_root.as_ref(),
        );
        if let Some(notice) = notice {
            app.timeline.push_notice(notice);
        }
    }
    app.follow_workspace_trust(was_trusted);
}

fn handle_stop_card_choice(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    card: &ApprovalRequest,
    option_id: &str,
) {
    match option_id {
        STOP_CARD_RAISE => {
            let raised = burin_tui_render::spend::raised_spend_limits(app.runtime.spend_limits());
            app.runtime.set_spend_limits(raised);
            app.spend_ceiling_source =
                burin_tui_util::agent_config::SpendCeilingSource::SessionRaise;
            let ceiling = burin_tui_render::spend::spend_ceiling_label(raised);
            // Re-arm harn's live ceiling for the active session so the resubmit
            // has headroom now; fall back to the spawn seed when no live engine
            // accepts it (burin#1561).
            let rearmed = app.session_id.as_deref().is_some_and(|session_id| {
                transport
                    .notify(
                        burin_tui_protocol::method::SESSION_SET_BUDGET,
                        crate::commands::budget_rearm_params(session_id, raised),
                    )
                    .is_ok()
            });
            let tail = if rearmed {
                "Resubmit to continue."
            } else {
                "It applies on the next Harn session."
            };
            app.set_ui_notice(Some(format!("Spend cap raised to {ceiling}. {tail}")));
        }
        // Stop and Review end the turn with the card's own closing line.
        _ => {
            let chosen = card.options.iter().find(|option| option.id == option_id);
            app.set_ui_notice_sticky(chosen.and_then(|option| option.reason.clone()));
            if option_id == STOP_CARD_REVIEW {
                app.open_overlay(Overlay::SessionOverview);
            }
        }
    }
    // Either way the budget-exhausted turn is terminal: finalize it. The user
    // just acted on the stop-card modal, so they are present — stay silent
    // (Cancelled), like a user-initiated cancel.
    finish_turn(app, TurnOutcome::Cancelled);
}
