use std::collections::HashSet;
use std::path::Path;

use anyhow::Result;
use burin_tui_commands::{dispatch, parse, ParsedCommand};
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::{McpClientSecretStore, ProviderCredentialStore};
use burin_tui_render::{FileMentionChip, PasteChip, FOLLOW_TRANSCRIPT_TAIL};
use burin_tui_state::{AgentStatus, MessageRole};
// `ImageAttachment` is referenced by full path in `image_block`.
use burin_tui_util::{
    git_checkpoint::{checkpoints_available, create_checkpoint},
    mcp_config, session_config,
};
use serde_json::{json, Value};

use crate::commands::AppCommandContext;

use crate::core::app::{App, PendingCredentialTarget, PromptQueueOrigin};
use crate::core::background_update::{
    BackgroundUpdate, PendingCheckpointSubmission, PromptCheckpointOutcome, PromptSave,
};

const DEFAULT_EMBED_THRESHOLD_BYTES: u64 = 100 * 1024;
const BINARY_SNIFF_BYTES: usize = 8 * 1024;

/// Submit the composer buffer. A `/`-prefixed line is parsed + dispatched as a
/// slash command (mutating state / sending ACP / opening overlays via
/// [`AppCommandContext`]); a `!`-prefixed line runs as a local shell command
/// whose output lands in the transcript + a composer paste chip (#2222);
/// anything else is sent as a `session/prompt`. No-op when the composer is
/// empty.
pub(in crate::core) fn submit_prompt(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    submit_prompt_with_checkpoint_policy(app, transport, PromptCheckpointPolicy::Configured)
}

/// Send the message a person pressed Enter on before the session could take it,
/// once the new runtime is up and no card is waiting. Text they changed
/// since then is theirs to send, so it stays in the box. Returns true when sent.
pub(in crate::core) fn submit_held_prompt(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<bool> {
    if app.prompt_held_until_ready.is_none()
        || app.pending_privacy_edit.is_some()
        || app.model_change_pending()
        || app.restart_harn_requested
        || app.approval.is_some()
    {
        return Ok(false);
    }
    let held = app.prompt_held_until_ready.take();
    if held.as_deref() != Some(app.composer.text().as_str()) {
        return Ok(false);
    }
    submit_prompt(app, transport)?;
    Ok(true)
}

/// Exercise composer submission without crossing the Git checkpoint boundary.
///
/// Routing-focused unit tests use this seam so their result depends on the
/// composer and transport contract they claim to verify, not on the checkout
/// that happened to contain the test process. The dedicated checkpoint tests
/// continue to call [`submit_prompt`] and cover the production policy.
#[cfg(test)]
pub(in crate::core) fn submit_prompt_without_checkpoint(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    submit_prompt_with_checkpoint_policy(app, transport, PromptCheckpointPolicy::Skip)
}

#[derive(Clone, Copy)]
enum PromptCheckpointPolicy {
    Configured,
    #[cfg(test)]
    Skip,
}

fn submit_prompt_with_checkpoint_policy(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    checkpoint_policy: PromptCheckpointPolicy,
) -> Result<()> {
    let reconfiguration_control = parse(&app.composer.text())
        .and_then(|command| burin_tui_commands::resolve(&command.name))
        .is_some_and(|name| matches!(name, "/restart-harn" | "/quit" | "/cancel"));
    if (app.pending_privacy_edit.is_some() || app.model_change_pending())
        && !reconfiguration_control
    {
        // The text stays in the box and goes out under the choice being applied.
        // Work from before the choice was already withdrawn with the edit.
        if !app.composer.is_empty() {
            app.prompt_held_until_ready = Some(app.composer.text());
        }
        app.set_ui_notice_sticky(Some(
            "Your message will send once your choice is applied.".to_string(),
        ));
        return Ok(());
    }
    if submit_pending_credential(app, transport) {
        return Ok(());
    }
    // A prompt is already parked on its checkpoint. Keep the composer text and
    // say why nothing happened rather than queueing a second parked prompt.
    if app.turn_waiting_for_checkpoint() {
        app.set_ui_notice(Some(
            "Still taking the safety checkpoint for the previous message.".to_string(),
        ));
        return Ok(());
    }
    // No-op only when there is nothing to send: an empty text buffer *and* no
    // attached images. An images-only prompt (#3219) is a valid turn.
    if app.composer.is_empty() && app.composer.images().is_empty() {
        return Ok(());
    }
    // A genuine submit ends any in-progress Up/Down history recall (#4051).
    app.reset_history_recall();
    // A genuine submit means the user is back at this session: clear any
    // lingering tab-title "ready" indicator (a fallback reset for terminals
    // that don't report focus changes).
    app.clear_ready_indicator();
    // `!` shell passthrough. Bare `!` is a no-op (the composer keeps its
    // text); `!cmd` never becomes a prompt turn.
    if let Some(command) = app.composer.text().trim().strip_prefix('!') {
        let command = command.trim().to_string();
        if command.is_empty() {
            return Ok(());
        }
        app.composer.take_command();
        app.composer_menu = None;
        super::bang::run_shell_passthrough(app, &command);
        return Ok(());
    }
    let is_command = parse(&app.composer.text()).is_some();
    if !is_command && super::image::images_need_another_model(app) {
        super::image::offer_image_model(app, transport);
        return Ok(());
    }
    // Read chip metadata before `take()` clears it. Slash commands consume
    // text only; prompt turns also send ACP resource blocks for active chips.
    let blocks = composer_prompt_blocks(app);
    // A descriptive label for an images-only turn so the local transcript bubble
    // isn't blank (the ACP text block is harmless when empty; this is purely the
    // client-side echo). Captured before `take()` clears the attachments.
    let image_only_label = if app.composer.is_empty() && !app.composer.images().is_empty() {
        Some(app.composer.image_strip_label())
    } else {
        None
    };
    let text = if is_command {
        app.composer.take_command()
    } else {
        app.composer.take()
    };
    // The raw typed line, captured before any images-only label substitution
    // so history stores exactly what the user typed (#4051).
    let typed_prompt = text.clone();
    let text = match image_only_label {
        Some(label) if text.trim().is_empty() => label,
        _ => text,
    };
    app.composer_menu = None;
    if let Some(parsed) = parse(&text) {
        app.command_line = Some(typed_prompt);
        let result = run_slash_command(app, transport, &parsed);
        app.command_line = None;
        return result;
    }
    // Not a command: submit as a prompt turn. Record the raw typed line in the
    // project-local prompt history for Up/Down recall + Ctrl+R search (#4051).
    // Empty/whitespace (e.g. an images-only turn) is skipped inside `append`.
    app.record_input_history(&typed_prompt);
    app.note_typed_words(&typed_prompt);
    // If the prompt names a well-known MCP server that isn't connected yet,
    // surface a one-line connect card so the user sees the sign-in/add step this
    // turn instead of the agent silently proceeding without the tool.
    surface_uninstalled_mcp_mentions(app, &text);
    if !should_create_git_checkpoint(app, checkpoint_policy) {
        return app.submit_prompt_blocks(transport, &text, blocks);
    }
    if app.privacy_holds_message(transport) {
        // The Enter that found the change belongs to the next engine.
        // Older queued messages have already gone back to the composer.
        app.enqueue_prompt(
            &text,
            blocks,
            None,
            app.runtime.mode(),
            PromptQueueOrigin::New,
        );
        app.scroll = FOLLOW_TRANSCRIPT_TAIL;
        return Ok(());
    }
    // The checkpoint must exist before the agent can touch the tree, so the
    // prompt waits for it — but the *loop* does not. `create_checkpoint` takes a
    // process-wide lock and runs `git add -A` (and, once retention trims,
    // `git gc`) across the whole worktree: measured at ~2s on this repository
    // and unbounded when another Burin process holds the lock. Run inline, that
    // is exactly as long as the keyboard and the screen are dead.
    // Answer Enter at once: the prompt goes on the transcript and the turn
    // clock starts now, not when the checkpoint lands a second or two later.
    // Until then the prompt looked swallowed. If the turn never starts, the
    // bubble is retracted and the text goes back to the composer, unless the
    // message is stored by then.
    let echoed_message_id = app.timeline.append_message(MessageRole::User, text.clone());
    if typed_prompt != text {
        app.typed_for
            .insert(echoed_message_id.clone(), typed_prompt);
    }
    app.scroll = FOLLOW_TRANSCRIPT_TAIL;
    app.last_prompt_checkpoint_ticket += 1;
    let ticket = app.last_prompt_checkpoint_ticket;
    let blocks = blocks.into();
    let save = app.request_prompt_save(transport, ticket, &echoed_message_id, &blocks);
    let session_id = app.session_id.clone();
    park_prompt(
        app,
        PendingCheckpointSubmission {
            text,
            blocks,
            echoed_message_id,
            mode: app.runtime.mode(),
            ticket,
            save,
            checkpoint_started: false,
            session_id,
            retry_of: None,
        },
    );
    Ok(())
}

fn run_slash_command(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    parsed: &ParsedCommand,
) -> Result<()> {
    if burin_tui_commands::resolve(&parsed.name).is_none() {
        let rendered = app
            .custom_commands
            .iter()
            .find(|command| command.name == parsed.name)
            .map(|command| {
                burin_tui_commands::render_custom_command(&command.template, &parsed.args)
            });
        if let Some(rendered) = rendered {
            return app.submit_text(transport, &rendered);
        }
    }
    dispatch_builtin_slash_command(app, transport, parsed);
    Ok(())
}

/// Send the newest message again when nothing has answered it. Harn continues
/// the stored message, so its bubble, id, and attachments stay.
pub(crate) fn retry_unanswered_prompt(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    let Some((prompt, message_id)) = app.unanswered_prompt() else {
        app.set_notice(burin_tui_util::localization::translate(
            "There is no unanswered message to send again.",
        ));
        return Ok(());
    };
    let text = prompt.text.clone();
    let echoed_message_id = prompt.id.clone();
    let message_id = message_id.to_owned();
    if !should_create_git_checkpoint(app, PromptCheckpointPolicy::Configured) {
        return app.send_prompt_again(
            transport,
            &text,
            &echoed_message_id,
            &message_id,
            app.runtime.mode(),
        );
    }
    app.last_prompt_checkpoint_ticket += 1;
    let ticket = app.last_prompt_checkpoint_ticket;
    let session_id = app.session_id.clone();
    park_prompt(
        app,
        PendingCheckpointSubmission {
            text,
            blocks: Default::default(),
            echoed_message_id,
            mode: app.runtime.mode(),
            ticket,
            save: PromptSave::Stored,
            checkpoint_started: false,
            session_id,
            retry_of: Some(message_id),
        },
    );
    Ok(())
}

/// Park a prompt until its checkpoint lands. The checkpoint waits for Harn's
/// answer to the save, so the message is on disk before the slow part starts.
fn park_prompt(app: &mut App, pending: PendingCheckpointSubmission) {
    let (ticket, save) = (pending.ticket, pending.save);
    app.pending_checkpoint_submission = Some(pending);
    // Routine preparation is part of starting the turn. Keep the working
    // indicator and cancellation active; disclose the checkpoint if it fails.
    app.runtime.mark_running(None);
    if save == PromptSave::Asked {
        after_answer_limit(app, BackgroundUpdate::PromptSaveOverdue { ticket });
    } else {
        start_prompt_checkpoint(app, ticket);
    }
}

/// How long Harn has to answer about a parked message before Burin goes on
/// without the answer.
const ANSWER_LIMIT: std::time::Duration = std::time::Duration::from_secs(2);

fn after_answer_limit(app: &App, overdue: BackgroundUpdate) {
    let updates = app.background_sender();
    std::thread::spawn(move || {
        std::thread::sleep(ANSWER_LIMIT);
        let _ = updates.send(overdue);
    });
}

/// Harn answered the save of the message parked under `ticket`.
pub(in crate::core) fn prompt_save_answered(app: &mut App, ticket: u64, save: PromptSave) {
    if let Some(pending) = app
        .pending_checkpoint_submission
        .as_mut()
        .filter(|pending| pending.ticket == ticket)
    {
        pending.save = save;
        start_prompt_checkpoint(app, ticket);
    } else if let Some(pending) = app
        .prompt_take_back
        .as_mut()
        .filter(|pending| pending.ticket == ticket)
    {
        pending.save = save;
        match save {
            PromptSave::No => finish_take_back(app, ticket, true),
            // The next runtime pass asks Harn to remove it.
            PromptSave::Asked | PromptSave::Stored | PromptSave::Removing => {}
        }
    }
}

/// Hand the pre-turn checkpoint of the message parked under `ticket` to a
/// worker, once.
pub(in crate::core) fn start_prompt_checkpoint(app: &mut App, ticket: u64) {
    let Some(pending) = app
        .pending_checkpoint_submission
        .as_mut()
        .filter(|pending| pending.ticket == ticket && !pending.checkpoint_started)
    else {
        return;
    };
    pending.checkpoint_started = true;
    let project_root = app.project_root.clone();
    let updates = app.background_sender();
    // A plain thread, not `spawn_blocking`: this path is reached from every
    // synchronous `apply_action` call site, including unit tests that run with
    // no tokio runtime installed.
    let spawned = std::thread::Builder::new()
        .name("burin-prompt-checkpoint".to_string())
        .spawn(move || {
            let outcome = match create_checkpoint(&project_root, "tui-agent") {
                Ok(checkpoint) => PromptCheckpointOutcome::Created(checkpoint.id),
                // A workspace outside Git has no checkpoint to offer and never
                // asked for one. Now that the safety net is on by default, that
                // is an ordinary state, not a reason to refuse the prompt.
                Err(_) if !checkpoints_available(&project_root) => {
                    PromptCheckpointOutcome::Unavailable
                }
                Err(message) => PromptCheckpointOutcome::Failed(message),
            };
            let _ = updates.send(BackgroundUpdate::PromptCheckpointReady { ticket, outcome });
        });
    if spawned.is_err() {
        // No worker means no checkpoint and no callback, so resolve here rather
        // than leaving the prompt parked forever.
        deliver_prompt_checkpoint_locally(
            app,
            PromptCheckpointOutcome::Failed("could not start the checkpoint worker".to_string()),
        );
    }
}

fn deliver_prompt_checkpoint_locally(app: &mut App, outcome: PromptCheckpointOutcome) {
    let Some(pending) = app.pending_checkpoint_submission.take() else {
        return;
    };
    release_unsent_prompt(app, &pending);
    if let PromptCheckpointOutcome::Failed(message) = outcome {
        app.set_ui_notice_sticky(Some(format!(
            "Could not create Git checkpoint; prompt was not submitted: {message}"
        )));
    }
}

/// Release a parked prompt now that its checkpoint has resolved.
///
/// Called from the frame loop, where the transport is in hand. A worker keeps
/// running after Esc cancels its prompt, so its late result may arrive while a
/// newer prompt is parked on a checkpoint of its own. `ticket` ties the result
/// to the submission it was taken for; any other result releases nothing.
pub(in crate::core) fn deliver_pending_checkpoint_submission(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    ticket: u64,
    outcome: PromptCheckpointOutcome,
) -> Result<()> {
    let checkpoint_id = match &outcome {
        PromptCheckpointOutcome::Created(id) => Some(id.clone()),
        _ => None,
    };
    if app
        .pending_checkpoint_submission
        .as_ref()
        .is_none_or(|pending| pending.ticket != ticket)
    {
        return Ok(());
    }
    if matches!(outcome, PromptCheckpointOutcome::Failed(_)) {
        deliver_prompt_checkpoint_locally(app, outcome);
        return Ok(());
    }
    let Some(pending) = app.pending_checkpoint_submission.take() else {
        return Ok(());
    };
    app.runtime.set_running_phase(None);
    app.set_ui_notice(None);
    let queued_before = app.queued_prompts.len();
    // The bubble went up on Enter, so the submit must not echo it again.
    let result = match &pending.retry_of {
        Some(message_id) => app.send_prompt_again(
            transport,
            &pending.text,
            &pending.echoed_message_id,
            message_id,
            pending.mode,
        ),
        None => app.submit_prompt_blocks_with_existing_echo(
            transport,
            &pending.text,
            pending.blocks.to_vec(),
            pending.echoed_message_id.clone(),
            pending.mode,
        ),
    };
    if !app.is_turn_active() && app.queued_prompts.len() == queued_before {
        // Neither sent nor held for later (the send failed, or a restore was
        // still loading), so the early echo would claim a turn that never ran.
        release_unsent_prompt(app, &pending);
    }
    if result.is_ok() {
        if let Some(id) = checkpoint_id {
            // Silently. Now that the safety net runs on every prompt, announcing
            // it would put two lines of chrome in front of the user every turn
            // to report that nothing has gone wrong yet. The undo point is
            // offered where it is actually wanted: the review window carries the
            // revert id for the run just finished, and `/checkpoint list` names
            // every checkpoint. An explicit `/checkpoint create` still confirms,
            // because there the user asked.
            app.overlay_data.review.set_run_checkpoint_id(Some(id));
        }
    }
    result
}

/// Take the parked prompt's checkpoint on this thread and release it.
///
/// The production path never does this — that is the whole point of the parking
/// — but a test that asserts on what reached the wire needs the two halves in
/// one call. Tests that only care about routing use
/// [`submit_prompt_without_checkpoint`] instead.
#[cfg(test)]
pub(in crate::core) fn settle_pending_checkpoint_submission(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    let Some(ticket) = app
        .pending_checkpoint_submission
        .as_ref()
        .map(|pending| pending.ticket)
    else {
        return Ok(());
    };
    let outcome = match create_checkpoint(&app.project_root, "tui-agent") {
        Ok(checkpoint) => PromptCheckpointOutcome::Created(checkpoint.id),
        Err(_) if !checkpoints_available(&app.project_root) => PromptCheckpointOutcome::Unavailable,
        Err(message) => PromptCheckpointOutcome::Failed(message),
    };
    deliver_pending_checkpoint_submission(app, transport, ticket, outcome)
}

/// End preparation without starting a turn or removing a saved message.
pub(in crate::core) fn cancel_pending_checkpoint_submission(app: &mut App) -> bool {
    let Some(pending) = app.pending_checkpoint_submission.take() else {
        return false;
    };
    app.put_back_deferred_conversation_command();
    release_unsent_prompt(app, &pending);
    true
}

/// Esc before the turn started: the person takes the message back. A stored one
/// has to leave the history first, so that no model ever reads two versions of
/// it; its bubble stays until Harn confirms that.
pub(in crate::core) fn take_back_parked_prompt(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> bool {
    let removable = app
        .pending_checkpoint_submission
        .as_ref()
        .is_some_and(|pending| {
            pending.retry_of.is_none()
                && matches!(pending.save, PromptSave::Asked | PromptSave::Stored)
        });
    if !removable {
        return false;
    }
    let Some(pending) = app.pending_checkpoint_submission.take() else {
        return false;
    };
    let ticket = pending.ticket;
    app.prompt_take_back = Some(pending);
    app.runtime.set_running_phase(None);
    app.runtime.set_status(AgentStatus::Idle);
    after_answer_limit(app, BackgroundUpdate::PromptTakeBackOverdue { ticket });
    app.request_prompt_take_back(transport);
    true
}

/// Harn removed the message from the history, or did not.
pub(in crate::core) fn finish_take_back(app: &mut App, ticket: u64, removed: bool) {
    let Some(pending) = app
        .prompt_take_back
        .take_if(|pending| pending.ticket == ticket)
    else {
        return;
    };
    if removed {
        withdraw_echoed_prompt(app, &pending);
    } else {
        app.set_ui_notice_sticky(Some(
            burin_tui_util::localization::translate(
                "Could not take the message back. It stays in the conversation.",
            )
            .to_string(),
        ));
    }
}

/// End a prompt whose turn never started. A stored message stays where it is
/// and shows as not answered; any other goes back to the composer.
fn release_unsent_prompt(app: &mut App, pending: &PendingCheckpointSubmission) {
    if pending.save == PromptSave::No {
        withdraw_echoed_prompt(app, pending);
    } else {
        app.runtime.set_running_phase(None);
        app.runtime.set_status(AgentStatus::Idle);
    }
}

/// Undo the early echo of a prompt whose turn never started: drop its bubble,
/// stop the turn clock, and hand the message back to the composer, in front of
/// a draft written since.
fn withdraw_echoed_prompt(app: &mut App, pending: &PendingCheckpointSubmission) {
    app.timeline.retract_message(&pending.echoed_message_id);
    app.runtime.set_running_phase(None);
    app.runtime.set_status(AgentStatus::Idle);
    put_back_in_composer(app, Some(&pending.echoed_message_id), &pending.blocks);
}

/// Run the one conversation-mutating command that the dispatcher deferred
/// while a turn was active. This is intentionally called only after a terminal
/// render event; local cancellation is a lifecycle transition that discards the
/// queued intent rather than pretending the engine reached a safe boundary.
pub(in crate::core) fn run_deferred_conversation_command(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> bool {
    if app.turn_in_flight() {
        return false;
    }
    let Some(parsed) = app.take_deferred_conversation_command() else {
        return false;
    };
    dispatch_builtin_slash_command(app, transport, &parsed);
    app.command_line = None;
    true
}

fn dispatch_builtin_slash_command(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    parsed: &ParsedCommand,
) {
    app.clear_notices();
    let mut ctx = AppCommandContext::new(app, transport);
    match dispatch(&mut ctx, parsed) {
        Ok(Some(message)) => app.set_ui_notice(Some(message)),
        Ok(None) => {}
        Err(message) => app.set_ui_notice_sticky(Some(message)),
    }
}

/// Push a persistent connect card when the prompt references a well-known MCP
/// server (from Harn's preset catalog) that is not yet in `mcp.json`. It only
/// nudges for servers the user hasn't configured — an already-configured server
/// that merely needs re-auth is handled reactively by the `mcp_auth_required`
/// path. Quiet by construction: no mention, or all mentioned servers already
/// configured, writes nothing.
fn surface_uninstalled_mcp_mentions(app: &mut App, text: &str) {
    let mut names = Vec::new();
    for preset in crate::mcp_presets::detect_mentions(text) {
        // On a read error, err toward silence rather than a spurious prompt.
        let configured =
            mcp_config::server_is_configured(&app.project_root, &preset.id).unwrap_or(true);
        if !configured {
            names.push((preset.id.clone(), preset.name.clone()));
        }
    }
    if names.is_empty() {
        return;
    }
    let card = if names.len() == 1 {
        let (id, name) = &names[0];
        format!("🔌 {name} isn't connected yet. Run `/mcp add {id}` to connect it and I'll use it.")
    } else {
        let list = names
            .iter()
            .map(|(id, name)| format!("{name} (`/mcp add {id}`)"))
            .collect::<Vec<_>>()
            .join(", ");
        format!("🔌 These servers aren't connected yet: {list}.")
    };
    app.set_app_notice(card);
}

fn should_create_git_checkpoint(app: &App, policy: PromptCheckpointPolicy) -> bool {
    match policy {
        PromptCheckpointPolicy::Configured => git_checkpoint_enabled_for_submission(
            app.session_id.is_some(),
            app.is_turn_active(),
            &session_config::load(),
        ),
        #[cfg(test)]
        PromptCheckpointPolicy::Skip => false,
    }
}

fn git_checkpoint_enabled_for_submission(
    has_session: bool,
    turn_active: bool,
    config: &session_config::SessionConfig,
) -> bool {
    has_session && !turn_active && config.git_checkpoint_enabled()
}

fn submit_pending_credential(app: &mut App, transport: &dyn AcpClientTransport) -> bool {
    let Some(target) = app
        .pending_credential_entry
        .as_ref()
        .map(|pending| pending.target.clone())
    else {
        return false;
    };
    let label = target.label();
    let secret = zeroize::Zeroizing::new(app.composer.text().to_string());
    if super::private_input::submit(app, transport, &target, &secret) {
        return true;
    }
    if secret.trim().is_empty() {
        app.set_ui_notice_sticky(Some(format!("Credential for {label} cannot be empty.")));
        return true;
    }
    if secret.contains(['\n', '\r']) {
        app.set_ui_notice_sticky(Some(format!("Credential for {label} must be one line.")));
        return true;
    }

    app.composer.clear();
    app.composer_menu = None;
    app.pending_credential_entry = None;
    let message = match target {
        PendingCredentialTarget::Provider { provider } => {
            store_provider_credential(app, &provider, &provider, &secret)
        }
        PendingCredentialTarget::ConnectedService { account, service } => {
            store_connected_service_credential(app, &account, &service, &secret)
        }
        PendingCredentialTarget::McpClientSecret { server } => {
            store_mcp_client_secret(app, transport, &server, &secret)
        }
        PendingCredentialTarget::SessionInput { .. } => unreachable!(),
    };
    app.set_ui_notice(Some(message));
    true
}

fn store_provider_credential(app: &mut App, account: &str, label: &str, secret: &str) -> String {
    match ProviderCredentialStore::new().and_then(|store| store.set(account, secret)) {
        Ok(()) => {
            app.refresh_setup_guide();
            let source =
                burin_tui_util::model_catalog::ProviderCatalog::load_for_project(&app.project_root)
                    .and_then(|catalog| {
                        let provider = catalog
                            .providers
                            .iter()
                            .find(|provider| provider.id == account)?;
                        burin_tui_util::provider_env::resolve_credential(
                            &app.project_root,
                            account,
                            &provider.auth.env,
                            None,
                        )
                        .ok()
                        .flatten()
                        .map(|(source, _)| source)
                    });
            use burin_tui_util::provider_env::CredentialSource;
            match source {
                Some(CredentialSource::Environment(name)) => format!(
                    "Stored credential for {label}. This session still uses {name} from its launch environment. Update it, or unset it in your shell or .env file to use the saved key, then restart Burin."
                ),
                Some(CredentialSource::Dotenv(name)) => format!(
                    "Stored credential for {label}. {name} in your .env file takes priority over the saved key. Update it, or remove it to use the saved key, then restart Burin."
                ),
                _ => format!("Stored credential for {label}"),
            }
        }
        Err(error) => format!("Could not store credential for {label}: {error}"),
    }
}

fn store_connected_service_credential(
    app: &mut App,
    account: &str,
    label: &str,
    secret: &str,
) -> String {
    if let Err(error) = ProviderCredentialStore::new().and_then(|store| store.set(account, secret))
    {
        return format!("Could not store credential for {label}: {error}");
    }
    app.refresh_setup_guide();
    let Some(service) = burin_tui_util::connected_services::ConnectedService::parse(label) else {
        return format!("Stored credential for {label}");
    };
    match burin_tui_util::connected_services::set_enabled(service, true) {
        Ok(_) => {
            match crate::commands::refresh_connected_services(app) {
                Ok(_) => format!("Stored the {label} key and refreshed this session. Run /services to check stored credentials in a new session."),
                Err(error) => format!("Stored the {label} key, but could not refresh service availability: {error}"),
            }
        }
        Err(error) => {
            format!("Stored credential for {label}, but Burin could not enable it: {error}")
        }
    }
}

fn store_mcp_client_secret(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    server: &mcp_config::McpHttpServerConfig,
    secret: &str,
) -> String {
    let Some(secret_id) = server.client_secret_id.as_deref() else {
        return format!(
            "Could not store MCP client secret for {}: OAuth client secret id was not resolved.",
            server.name
        );
    };
    if let Err(error) =
        McpClientSecretStore::new(&app.project_root).set_client_secret(secret_id, secret)
    {
        return format!(
            "Could not store MCP client secret for {}: {error}",
            server.name
        );
    }
    let path = match mcp_config::upsert_user_http_server(server) {
        Ok(path) => path,
        Err(error) => {
            return format!(
                "Stored OAuth client secret as {secret_id}, but could not write MCP config for {}: {error}",
                server.name
            );
        }
    };
    let refresh = app
        .request_mcp_catalog(transport)
        .err()
        .map(|error| format!(" Catalog refresh failed: {error}"))
        .unwrap_or_default();
    format!(
        "Added MCP HTTP server {} in {}; stored OAuth client secret as {}.{}",
        server.name,
        path.display(),
        secret_id,
        refresh
    )
}

fn composer_prompt_blocks(app: &App) -> Vec<Value> {
    let text = app.composer.text();
    let mut blocks = vec![json!({ "type": "text", "text": text.trim() })];
    let mut attached = HashSet::new();

    for chip in app.composer.file_mentions() {
        if !text.contains(&chip.label()) || !attached.insert(chip.id.clone()) {
            continue;
        }
        if let Some(block) = file_mention_block(chip) {
            blocks.push(block);
        }
    }

    for chip in app.composer.pastes() {
        if !text.contains(&chip.label()) || !attached.insert(chip.id.clone()) {
            continue;
        }
        blocks.push(paste_chip_block(chip));
    }

    // Image attachments (#3219) have no inline buffer label — they always ship
    // as ACP `image` content blocks. Harn (>= v0.8.154) normalizes these and
    // forwards them as a multimodal message part to vision-capable providers
    // (see `harn-serve` `normalize_acp_prompt_block`).
    for image in app.composer.images() {
        blocks.push(image_block(image));
    }

    blocks
}

/// The reverse of [`composer_prompt_blocks`]: put a message nobody read back in
/// front of the draft, with its images, pastes, and files. When Burin wrote the
/// chat message `echo_id`, what was typed for it goes back instead.
pub(in crate::core) fn put_back_in_composer(
    app: &mut App,
    echo_id: Option<&str>,
    blocks: &[Value],
) {
    let typed = echo_id.and_then(|id| app.typed_for.remove(id));
    let (mut text, mut pastes, mut files) = ("", Vec::new(), Vec::new());
    // Images keep the order of the texts they came with.
    let later = app.composer.images().to_vec();
    app.composer.clear_images();
    for block in blocks {
        let source = block.get("resource").unwrap_or(block);
        let field = |name: &str| source[name].as_str().unwrap_or_default();
        if block["type"] == "text" {
            text = field("text");
        } else if block["type"] == "image" {
            let (mime, data) = (field("mimeType"), field("data"));
            app.composer
                .attach_image(mime, data, data.len() / 4 * 3, "clipboard");
        } else if let Some(id) = field("uri").strip_prefix(PASTE_URI) {
            pastes.push(PasteChip::new(id, field("text")));
        } else {
            let path = Path::new(&app.project_root).join(field("name"));
            files.push(FileMentionChip {
                id: field("uri").to_string(),
                relative_path: field("name").to_string(),
                absolute_path: path.to_string_lossy().into_owned(),
                is_dir: path.is_dir(),
                byte_len: None,
            });
        }
    }
    for image in later {
        app.composer.attach_image(
            image.mime_type,
            image.data_base64,
            image.byte_len,
            image.source,
        );
    }
    let text = typed.as_deref().unwrap_or(text);
    app.composer.put_back(text, pastes, files);
}

/// An ACP `image` content block carrying base64 bytes. The shape matches
/// `harn-serve`'s `AcpContentBlock::Image` (mimeType + data), which it
/// re-emits to the provider as a multimodal image part.
fn image_block(image: &burin_tui_render::ImageAttachment) -> Value {
    json!({
        "type": "image",
        "mimeType": image.mime_type,
        "data": image.data_base64,
    })
}

fn file_mention_block(chip: &FileMentionChip) -> Option<Value> {
    let uri = file_uri(&chip.absolute_path);
    let mime_type = guess_mime_type(&chip.absolute_path);
    if chip.is_dir {
        return Some(json!({
            "type": "resource_link",
            "uri": uri,
            "name": chip.relative_path,
            "mimeType": mime_type,
        }));
    }
    let size = chip.byte_len.unwrap_or_else(|| {
        std::fs::metadata(&chip.absolute_path)
            .map(|metadata| metadata.len())
            .unwrap_or(0)
    });
    if size <= DEFAULT_EMBED_THRESHOLD_BYTES && !is_likely_binary(&chip.absolute_path) {
        if let Ok(text) = std::fs::read_to_string(&chip.absolute_path) {
            return Some(json!({
                "type": "resource",
                "resource": {
                    "uri": uri,
                    "name": chip.relative_path,
                    "mimeType": mime_type,
                    "text": text,
                },
            }));
        }
    }
    Some(json!({
        "type": "resource_link",
        "uri": uri,
        "name": chip.relative_path,
        "mimeType": mime_type,
        "size": size,
    }))
}

const PASTE_URI: &str = "memory://composer-paste/";

fn paste_chip_block(chip: &PasteChip) -> Value {
    json!({
        "type": "resource",
        "resource": {
            "uri": format!("{PASTE_URI}{}", chip.id),
            "name": format!("pasted-{}.txt", chip.id),
            "mimeType": "text/plain",
            "text": chip.full_text.clone(),
        },
    })
}

fn is_likely_binary(path: &str) -> bool {
    let Ok(mut file) = std::fs::File::open(path) else {
        return true;
    };
    let mut buf = [0_u8; BINARY_SNIFF_BYTES];
    match std::io::Read::read(&mut file, &mut buf) {
        Ok(n) => buf[..n].contains(&0),
        Err(_) => true,
    }
}

fn guess_mime_type(path: &str) -> &'static str {
    match Path::new(path)
        .extension()
        .and_then(|ext| ext.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("txt") => "text/plain",
        Some("md" | "markdown") => "text/markdown",
        Some("json") => "application/json",
        Some("jsonl") => "application/x-ndjson",
        Some("yaml" | "yml") => "application/yaml",
        Some("toml") => "application/toml",
        Some("xml") => "application/xml",
        Some("pdf") => "application/pdf",
        Some("rtf") => "application/rtf",
        Some("doc") => "application/msword",
        Some("docx") => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        Some("ppt") => "application/vnd.ms-powerpoint",
        Some("pptx") => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        Some("xls") => "application/vnd.ms-excel",
        Some("xlsx") => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        Some("odt") => "application/vnd.oasis.opendocument.text",
        Some("odp") => "application/vnd.oasis.opendocument.presentation",
        Some("ods") => "application/vnd.oasis.opendocument.spreadsheet",
        Some("csv") => "text/csv",
        Some("tsv") => "text/tab-separated-values",
        Some("html") => "text/html",
        Some("css") => "text/css",
        Some("js" | "jsx") => "text/javascript",
        Some("ts" | "tsx") => "text/typescript",
        Some("swift") => "text/x-swift",
        Some("rs") => "text/rust",
        Some("go") => "text/x-go",
        Some("py") => "text/x-python",
        Some("rb") => "text/x-ruby",
        Some("java") => "text/x-java-source",
        Some("c" | "h") => "text/x-c",
        Some("cpp" | "hpp") => "text/x-c++",
        Some("sh" | "bash" | "zsh") => "text/x-shellscript",
        Some("harn") => "text/x-harn",
        _ => "application/octet-stream",
    }
}

fn file_uri(path: &str) -> String {
    let normalized = if std::path::MAIN_SEPARATOR == '\\' {
        path.replace('\\', "/")
    } else {
        path.to_string()
    };
    let prefix = if normalized.starts_with('/') {
        "file://"
    } else {
        "file:///"
    };
    format!("{prefix}{}", percent_encode_path(&normalized))
}

fn percent_encode_path(path: &str) -> String {
    let mut out = String::new();
    for byte in path.as_bytes() {
        match *byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => {
                out.push(char::from(*byte))
            }
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::{git_checkpoint_enabled_for_submission, guess_mime_type};
    use burin_tui_util::session_config::SessionConfig;

    #[test]
    fn guesses_document_mime_types() {
        let cases = [
            ("report.PDF", "application/pdf"),
            (
                "findings.docx",
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            ),
            (
                "deck.pptx",
                "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            ),
            (
                "sheet.xlsx",
                "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            ),
            ("notes.odt", "application/vnd.oasis.opendocument.text"),
        ];
        for (path, expected) in cases {
            assert_eq!(guess_mime_type(path), expected);
        }
    }

    #[test]
    fn explicit_checkpoint_disable_blocks_the_submit_path() {
        let config = SessionConfig {
            git_checkpoint: Some(false),
            ..SessionConfig::default()
        };

        assert!(!git_checkpoint_enabled_for_submission(true, false, &config));
    }

    /// A user who never opened settings still gets an undo point for the turn
    /// that goes wrong, which is the only turn they would have wanted one for
    /// (#4285).
    #[test]
    fn a_user_who_never_configured_anything_still_gets_a_checkpoint() {
        let config = SessionConfig::default();

        assert!(git_checkpoint_enabled_for_submission(true, false, &config));
    }
}
