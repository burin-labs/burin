//! `/doctor`: test the session and the sign-in, then list the facts.
//!
//! The report shows what this process can test at once. The engine and the
//! provider answer later, each in its own notice.

use std::time::{Duration, Instant};

use burin_tui_engine::{check_sign_in, AcpClientTransport, SignInCheck};
use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::localization::translate;
use burin_tui_util::localized_format;
use burin_tui_util::model_catalog::ProviderCatalog;
use burin_tui_util::provider_env::{self, DurableCredentialSource};

use crate::core::{App, BackgroundUpdate, PendingCommandResponse};

/// How long the engine may take to answer before the report calls it stuck.
const ENGINE_ANSWER_LIMIT: Duration = Duration::from_secs(10);

pub(super) fn report(app: &mut App, transport: &dyn AcpClientTransport) -> String {
    let mut lines = vec![
        translate("Burin doctor").to_string(),
        localized_format!("Project: {}", app.project_root),
        localized_format!(
            "Session: {}",
            app.session_id
                .as_deref()
                .unwrap_or(translate("not started"))
        ),
    ];
    let engine_request = ask_engine(app, transport, &mut lines);
    lines.push(
        match burin_tui_util::conversation_store::conversation_persistence_selftest(
            &app.project_root,
        ) {
            Ok(()) => translate("Saving conversations: works").to_string(),
            Err(reason) => {
                localized_format!("Saving conversations: failed. {reason}", reason = reason)
            }
        },
    );
    lines.push(
        if burin_tui_permissions::workspace_is_untrusted_read_only(&app.project_root) {
            translate("Folder: read-only. Run /trust to let Burin make changes.")
        } else {
            translate("Folder: trusted")
        }
        .to_string(),
    );
    lines.push(start_sign_in_check(app, engine_request));
    lines.extend(tool_server_lines(&app.project_root));
    lines.push(localized_format!(
        "Custom commands: {} loaded",
        app.custom_commands.len()
    ));

    if app.startup_diagnostics.is_empty() {
        lines.push(translate("Startup diagnostics: none").to_string());
    } else {
        lines.push(localized_format!(
            "Startup diagnostics: {}",
            app.startup_diagnostics.len()
        ));
        lines.extend(
            app.startup_diagnostics
                .iter()
                .map(|message| format!("- {message}")),
        );
    }

    lines.push(burin_tui_engine::loopback_status_line());
    lines.extend(app.cancelled_prompt_receipts.diagnostic_lines());
    lines.push(String::new());
    lines.push(translate("Related commands: /settings, /debug, /stats, /env profile doctor, /env sync doctor, /worktree-prune").to_string());
    lines.join("\n")
}

/// Name each tool server whose program is missing. Nothing is started, so a
/// program that is installed but fails is not noticed here.
fn tool_server_lines(project_root: &str) -> Vec<String> {
    let servers = match burin_tui_util::mcp_config::local_server_programs(project_root) {
        Ok(servers) => servers,
        Err(reason) => {
            return vec![localized_format!(
                "MCP servers: the settings could not be read. {reason}",
                reason = reason
            )]
        }
    };
    if !servers.is_empty() && servers.iter().all(|server| server.installed) {
        return vec![translate("MCP servers: their programs are installed").to_string()];
    }
    servers
        .iter()
        .filter(|server| !server.installed)
        .map(|server| {
            localized_format!(
                "MCP server {server}: {program} was not found. Install it or correct the name.",
                server = server.server,
                program = server.program
            )
        })
        .collect()
}

/// Ask the engine a question that changes nothing, so a dead one shows.
fn ask_engine(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    lines: &mut Vec<String>,
) -> Option<u64> {
    let Some(session_id) = app.session_id.clone() else {
        lines.push(translate("Engine: not checked until the session starts").to_string());
        return None;
    };
    let asked = transport.request(
        burin_tui_protocol::method::SESSION_PENDING_PROMPTS,
        serde_json::json!({ "sessionId": session_id }),
    );
    match asked {
        Ok(request_id) => {
            app.track_command_response(request_id, PendingCommandResponse::Doctor);
            lines.push(translate("Engine: checking").to_string());
            Some(request_id)
        }
        Err(_) => {
            lines.push(translate("Engine: stopped. Run /restart-harn.").to_string());
            None
        }
    }
}

/// Reading a saved key and asking a provider can both block, so they run on a
/// worker. The returned line says what is being tested.
fn start_sign_in_check(app: &App, engine_request: Option<u64>) -> String {
    let selected = app.host_session_controls.selected_model();
    let provider = app.provider_display_name(&selected.provider);
    let allowed = burin_tui_engine::data_controls_preview(
        &selected.provider,
        &selected.model,
        app.settings_config_path.as_deref(),
    )
    .is_ok_and(|preview| preview.admission_refusal_rule.is_none());
    let (project_root, updates) = (app.project_root.clone(), app.background_sender());
    let (provider_id, name) = (selected.provider.clone(), provider.clone());
    let started = Instant::now();
    std::thread::spawn(move || {
        if allowed {
            let message = sign_in_result(&project_root, &provider_id, &name);
            let _ = updates.send(BackgroundUpdate::Notice(message));
        }
        if let Some(request_id) = engine_request {
            std::thread::sleep(ENGINE_ANSWER_LIMIT.saturating_sub(started.elapsed()));
            let _ = updates.send(BackgroundUpdate::DoctorEngineOverdue { request_id });
        }
    });
    if allowed {
        localized_format!("Sign-in: checking {provider}", provider = provider)
    } else {
        localized_format!(
            "Sign-in: not checked, because your privacy setting blocks {provider}. Run /setup privacy to change it.",
            provider = provider
        )
    }
}

pub(crate) fn sign_in_result(project_root: &str, provider_id: &str, provider: &str) -> String {
    let catalog = ProviderCatalog::load_for_project(project_root);
    let auth = catalog
        .iter()
        .flat_map(|catalog| &catalog.providers)
        .find(|entry| entry.id == provider_id)
        .map(|entry| &entry.auth);
    let store = ProviderCredentialStore::default_durable_source();
    let key = match auth {
        Some(auth) if !auth.env.is_empty() => {
            match provider_env::resolve_credential(
                project_root,
                provider_id,
                &auth.env,
                store
                    .as_ref()
                    .map(|store| store as &dyn DurableCredentialSource),
            ) {
                Ok(Some((_, key))) => Some(key),
                Ok(None) if auth.required => {
                    return localized_format!(
                        "Sign-in: no key for {provider}. Run /keys set {id} to add one.",
                        provider = provider,
                        id = provider_id
                    )
                }
                Ok(None) => None,
                Err(_) => {
                    return translate("Sign-in: the saved keys could not be read.").to_string()
                }
            }
        }
        _ => None,
    };
    match check_sign_in(project_root, provider_id, key.as_deref()) {
        SignInCheck::Accepted => {
            localized_format!("Sign-in: {provider} accepts your key.", provider = provider)
        }
        SignInCheck::Answers if key.is_none() => {
            localized_format!("Sign-in: {provider} answers.", provider = provider)
        }
        SignInCheck::Answers => localized_format!(
            "Sign-in: {provider} answers, but does not say whether your key works.",
            provider = provider
        ),
        SignInCheck::Refused { status } => localized_format!(
            "Sign-in: {provider} refused your key (status {status}). Run /keys set {id} to replace it.",
            provider = provider,
            status = status,
            id = provider_id
        ),
        SignInCheck::Unexpected { status } => localized_format!(
            "Sign-in: {provider} answered with status {status}. Try again later, or check your key.",
            provider = provider,
            status = status
        ),
        SignInCheck::Unreachable => localized_format!(
            "Sign-in: could not reach {provider}. Check that you are online and the address is right.",
            provider = provider
        ),
        SignInCheck::NotCheckable => localized_format!(
            "Sign-in: {provider} cannot be checked from here. Send a message to test it.",
            provider = provider
        ),
    }
}
