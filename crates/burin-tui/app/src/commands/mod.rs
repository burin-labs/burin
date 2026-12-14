//! The app's [`CommandContext`] implementation — the seam that lets the
//! engine-free `burin-tui-commands` handlers mutate the real app stores, send
//! ACP requests through the live transport, open overlays, and quit.
//!
//! [`AppCommandContext`] borrows `&mut App` plus the `&dyn AcpClientTransport` for the
//! duration of one dispatch. The composer's `/`-prefixed lines route here via
//! [`crate::core::dispatch_slash`] instead of being submitted as a prompt.
//!
//! Fully-wired surfaces (resolve entirely through real app state / the bridge):
//! - mode (`/mode`,`/agent`,`/plan`,`/ask`,`/architect`) -> `RuntimeStore::set_mode`
//! - theme (`/theme`) -> the app's `theme` field
//! - overlays (`/model`,`/sessions`,`/timeline`,`/changelog`,`/stats`, …) ->
//!   `UiStateStore::set_overlay`
//! - conversation control (`/clear`,`/cancel`,`/quit`)
//! - reports (`/cost`,`/usage`,`/help`)
//! - feedback (`/feedback`,`/good`,`/bad`) -> portal-compatible session JSONL
//! - local policy (`/approve`,`/permissions`,`/approvals`) -> shared policy/approval store
//! - provider credentials (`/keys`) -> canonical host credential store
//! - local service helpers (`/portal`) -> app services
//! - Harn-delegated diagnostics (`/context`,`/env`,`/scan`,`/eval`,
//!   `/monitor-pr`,`/learn`,`/library`) -> shared pipeline driver
//! - worktree/disk hygiene (`/worktree-prune`,`/disk-doctor`) -> guarded
//!   git-worktree sweep in `burin_tui_util::worktree_prune` (dry-run by default)
//! - subagent lifecycle (`/subagents ...`) -> shared subagent Harn pipelines
//! - local workflow/session reports (`/workflows`,`/workflow supervisor ...`,
//!   `/session list|inspect`) -> shared leaf command runners
//! - memories (`/memory list|add|forget|accept|reject`) -> shared
//!   `knowledge/memory.harn` pipeline over the Harn session store
//! - workspace anchors (`/roots`,`/add-root`,`/reanchor`,`/fork-to-new-session`)
//!   -> live Harn ACP workspace/session primitives
//! - skill catalog reads/runs/scaffolds (`/skill`) and live injection toggle
//!   (`/skills`) -> shared SKILL.md discovery + host responder controls
//! - voice diagnostics (`/voice`) -> recorder/Whisper capability probes
//! - first-run provider/model setup (`/setup`) -> Harn catalog-derived status
//!   plus local dismissal state
//! - plan apply and staged filesystem controls
//!   (`/apply-mode`, `/apply`, `/discard-staged`) -> Harn mode/prompt +
//!   staged-FS ACP methods
//! - tool-call restore (`/restore`) and session rewind (`/rewind`) -> Harn FS
//!   snapshot + transcript ACP methods
//! - harnpack import (`/import-pack`) -> shared Harn workflow preview/run +
//!   trust-file helper
//! - local Agents API attach (`/attach`) -> shared attach inspect/task client,
//!   with completion reported through background updates
//! - Harn lifecycle (`/restart-harn`) -> in-process ACP supervisor restart +
//!   current-session reload
//! - ACP senders (`/fork`,`/side`,`/compact`) -> `transport.request(...)`
//! - messages the agent has not read (`/pending`,`/withdraw`,`/replace`) ->
//!   `session/pending_prompts` and `$/cancel_request` on delivery prompts
//!
//! The free helper functions this impl leans on are grouped into cohesive
//! submodules: [`tool_calls`] (the `/copy` `/expand` `/peek` `/restore`
//! `/show-paste` surface plus clipboard/ANSI utilities), [`account`] (`/keys` `/secrets`
//! `/variables`), [`services`] (Harn/native driver notices, `/portal`,
//! subagent arg parsing), and [`util`] (parse/format helpers). They
//! stay crate-private; the only items re-exported at `crate::commands::*` are
//! the dispatch seam itself.

mod accessibility;
mod account;
pub(crate) mod checkpoint;
mod connector_credentials;
mod context_report;
mod external_actions;
mod lane;
mod protected_profile;
pub(crate) mod run_program;
mod services;
mod session_inputs;
mod skills;
mod skills_dogfood;
pub(crate) mod tool_calls;
mod util;
mod voice;

use burin_tui_commands::{CommandResult, Overlay as CmdOverlay};
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::ProviderCredentialStore;
use burin_tui_state::Overlay as UiOverlay;
use burin_tui_util::{connectors, session_config};
#[cfg(test)]
use std::path::Path;
use std::path::PathBuf;

use crate::core::{App, InterruptOutcome};

use connector_credentials::{apply_burin_connector_credentials, connector_api_key_target};
use services::run_native_harn_command;
use util::model_selector_arg;

pub(crate) use util::budget_rearm_params;

/// One explicit credential check supplies both the visible status and the next
/// turn's service admission/operation facts.
pub(crate) fn refresh_connected_services(
    app: &App,
) -> Result<(connectors::ConnectStatusReport, Vec<String>), String> {
    let mut report =
        connectors::fetch_status(&app.project_root, connectors::StatusPurpose::Explicit)?;
    apply_burin_connector_credentials(&mut report);
    let admitted = app
        .host_session_controls
        .set_connected_service_report(&report);
    Ok((report, admitted))
}

mod context_impl;

#[cfg(test)]
mod connected_service_runtime_tests;

#[cfg(test)]
mod connected_service_recovery_tests {
    use super::*;
    use burin_tui_engine::ChannelTransport;
    use burin_tui_protocol::{HostResponder, HostResponse};
    use burin_tui_util::test_env::EnvGuard;
    use serde_json::json;

    #[test]
    fn services_disable_applies_to_next_turn_when_status_refresh_fails() {
        let root = tempfile::tempdir().unwrap();
        let env = EnvGuard::new(&[
            "BURIN_HOME",
            "BURIN_HARN_BINARY",
            "BURIN_SKIP_KEYCHAIN",
            "HARN_SECRET_PROVIDERS",
        ]);
        env.set("BURIN_HOME", root.path());
        env.set("BURIN_SKIP_KEYCHAIN", "1");
        env.set("HARN_SECRET_PROVIDERS", "env");
        let binary = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Sources/BurinCore/Resources/bin/harn")
            .canonicalize()
            .expect("Harn-linked app gate must install the pinned runtime");
        env.set("BURIN_HARN_BINARY", &binary);
        let report = connectors::parse_status(&json!({
            "schema_version": 1,
            "connectors": [{"id": "fixture", "installed": true, "usable": true, "status": "healthy",
                "service": {"name": "Fixture", "description": "Local fixture", "operations": [{"id": "list", "capability": "list", "purpose": "Read fixture entries", "effect": "read"}]}}]
        })).unwrap();
        let responder = burin_tui_host::BurinHostResponder::with_config(
            root.path(),
            burin_tui_host::HostConfig {
                connected_service_report: Some(report),
                ..Default::default()
            },
        );
        let read = || match responder.respond(
            "host/call",
            &json!({"name": "runtime.pipeline_input", "args": {}}),
        ) {
            HostResponse::Ok(value) => value,
            HostResponse::Err { message, .. } => panic!("{message}"),
        };
        assert_eq!(read()["connected_services"]["enabled"], json!(["fixture"]));
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.host_session_controls = responder.session_controls();
        std::fs::write(root.path().join("harn.toml"), "[package\n").unwrap();
        let (transport, _) = ChannelTransport::for_test();
        let mut context = AppCommandContext::new(&mut app, &transport);
        let result = context.connectors_action(&["disable".into(), "fixture".into()]);
        assert!(
            result.is_err(),
            "malformed project manifest must make the real refresh fail"
        );
        assert!(burin_tui_util::connected_services::load()
            .disabled
            .contains(
                &burin_tui_util::connected_services::ConnectedService::parse("fixture").unwrap()
            ));
        assert_eq!(
            read()["connected_services"]["enabled"],
            json!([]),
            "accepted disable must not leave a callable service after failed refresh"
        );
    }
}

mod env;
mod history;
mod mcp;
mod mouse;
mod review;
mod session;
mod subagents;

/// Borrows the app + transport for one slash-command dispatch.
pub struct AppCommandContext<'a> {
    pub app: &'a mut App,
    pub transport: &'a dyn AcpClientTransport,
    agent_config_path: Option<PathBuf>,
}

// Dispatch entry plus the small actions that need no module of their own.
// The `CommandContext` impl lives in `context_impl`; each command family's
// inherent methods live in the sibling module named for it.
impl<'a> AppCommandContext<'a> {
    /// Build a context for one dispatch.
    pub fn new(app: &'a mut App, transport: &'a dyn AcpClientTransport) -> Self {
        Self {
            app,
            transport,
            agent_config_path: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn new_with_agent_config_path(
        app: &'a mut App,
        transport: &'a dyn AcpClientTransport,
        path: &Path,
    ) -> Self {
        Self {
            app,
            transport,
            agent_config_path: Some(path.to_path_buf()),
        }
    }

    /// Map the command crate's overlay enum onto the UI-state overlay enum.
    fn ui_overlay_for(overlay: CmdOverlay) -> UiOverlay {
        match overlay {
            CmdOverlay::ModelPicker => UiOverlay::ModelPicker,
            CmdOverlay::SessionsPicker => UiOverlay::SessionsPicker,
            CmdOverlay::Timeline => UiOverlay::Timeline,
            CmdOverlay::Changelog => UiOverlay::Changelog,
            CmdOverlay::SessionOverview => UiOverlay::Stats,
            CmdOverlay::Subagents => UiOverlay::Subagents,
            CmdOverlay::Channels => UiOverlay::Channels,
            CmdOverlay::Prompts => UiOverlay::Prompts,
            CmdOverlay::SkillCatalog => UiOverlay::SkillCatalog,
            CmdOverlay::Review => UiOverlay::Review,
        }
    }

    /// `/services` (`/connectors`) — a thin adapter over the Harn-owned
    /// connector registry.
    /// `status` projects registry facts through the credential store served to
    /// the agent. `setup <id>` uses Harn's typed setup plan, accepts a single
    /// API key through Burin's hidden-entry flow, and launches Harn's typed
    /// browser OAuth lifecycle after the explicit `/services setup` command.
    fn connectors_action(&mut self, args: &[String]) -> CommandResult {
        let subcommand = args.first().map(String::as_str).unwrap_or("status");
        match subcommand {
            "status" | "list" | "refresh" => {
                let (report, admitted) = refresh_connected_services(self.app)?;
                // Report the surface the agent actually gets, not the override
                // list. A connector this session can use but that no Burin
                // setup flow ever recorded still belongs on this line.
                let admitted = admitted.join(", ");
                let admitted = if admitted.is_empty() {
                    "none"
                } else {
                    &admitted
                };
                Ok(Some(burin_tui_util::localized_format!("{}\nAvailable to the assistant: {admitted}",
                    connectors::render_status(&report), admitted = admitted)))
            }
            "setup" => {
                let Some(connector) = args.get(1).filter(|id| !id.trim().is_empty()) else {
                    return Ok(Some(burin_tui_util::localization::translate("Usage: /services setup <service>").to_string()));
                };
                let status = connectors::fetch_status(&self.app.project_root, connectors::StatusPurpose::Explicit)?;
                let connector = match connectors::resolve_setup_connector(&status, connector) {
                    Ok(connector) => connector,
                    Err(message) => return Ok(Some(message)),
                };
                let plan = connectors::fetch_setup_plan(&self.app.project_root, &connector)?;
                if connector_api_key_target(&plan).is_some() {
                    return self.setup_api_key_connector(&plan, &args[2..]);
                }
                if plan.launch_command.is_empty() {
                    return Ok(Some(connectors::render_setup_plan(&plan)));
                }
                let message = services::start_connected_service_setup(
                    self.app.project_root.clone(),
                    plan,
                    self.app.background_sender(),
                    self.app.connected_service_setup_in_progress.clone(),
                )?;
                Ok(Some(message))
            }
            "enable" | "disable" => {
                let Some(raw) = args.get(1).filter(|id| !id.trim().is_empty()) else {
                    return Ok(Some(
                        burin_tui_util::localization::translate("Usage: /services enable|disable <service>").to_string(),
                    ));
                };
                let Some(service) = burin_tui_util::connected_services::ConnectedService::parse(raw)
                else {
                    return Ok(Some(
                        burin_tui_util::localization::translate("Service names may use letters, numbers, '-', '.', and '_'.").to_string(),
                    ));
                };
                let enabled = subcommand == "enable";
                burin_tui_util::connected_services::set_enabled(service.clone(), enabled)
                    .map_err(|error| burin_tui_util::localized_format!("Could not update connected services: {error}", error = error))?;
                refresh_connected_services(self.app)?;
                Ok(Some(burin_tui_util::localized_format!("{} is {}. Stored credentials may need an explicit /services check in a new session.",
                    service.short_name(),
                    if enabled { burin_tui_util::localization::translate("enabled") } else { burin_tui_util::localization::translate("disabled") })))
            }
            _ => Ok(Some(
                burin_tui_util::localization::translate("Usage: /services [status] | /services setup <service> | /services enable|disable <service>").to_string(),
            )),
        }
    }

    fn setup_api_key_connector(
        &mut self,
        plan: &connectors::ConnectorSetupPlan,
        args: &[String],
    ) -> CommandResult {
        let target = connector_api_key_target(plan)
            .expect("caller dispatches only one-secret API-key plans");
        let service = burin_tui_util::connected_services::short_connector_name(&plan.connector);
        if args.is_empty() {
            self.app
                .begin_connected_service_credential_entry(target, service);
            return Ok(Some(burin_tui_util::localized_format!(
                "Paste the {} key, then press Enter. Input is hidden.",
                service
            )));
        }
        if args.len() != 2 || args.first().map(String::as_str) != Some("--from-env") {
            return Ok(Some(burin_tui_util::localized_format!(
                "Usage: /services setup {} [--from-env ENV_VAR]",
                service
            )));
        }
        let env_name = args.get(1).map(String::as_str).unwrap_or_default();
        if !util::env_var_name_is_safe(env_name) {
            return Ok(Some(
                burin_tui_util::localization::translate(
                    "Environment variable names may use only letters, numbers, and _.",
                )
                .to_string(),
            ));
        }
        let secret = std::env::var(env_name)
            .ok()
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| {
                burin_tui_util::localized_format!(
                    "Environment variable {env_name} is not set.",
                    env_name = env_name
                )
            })?;
        ProviderCredentialStore::new()
            .and_then(|store| store.set(target, &secret))
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not store the {service} key: {error}",
                    error = error,
                    service = service
                )
            })?;
        if let Some(connected_service) =
            burin_tui_util::connected_services::ConnectedService::parse(service)
        {
            burin_tui_util::connected_services::set_enabled(connected_service, true).map_err(
                |error| {
                    burin_tui_util::localized_format!(
                        "Stored the key, but could not enable {service}: {error}",
                        error = error,
                        service = service
                    )
                },
            )?;
            refresh_connected_services(self.app).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Stored the key, but could not refresh service availability: {error}",
                    error = error
                )
            })?;
        }
        Ok(Some(burin_tui_util::localized_format!("Stored the {service} key and refreshed this session. Run /services to check stored credentials in a new session.", service = service)))
    }

    fn model_action(&mut self, args: &[String]) -> CommandResult {
        if args.first().map(String::as_str) == Some("effort") {
            let Some(level) = args.get(1).filter(|_| args.len() == 2) else {
                return Err(burin_tui_util::localization::translate(
                    "Usage: /model effort <level|auto> (for example: low, high, max, auto).",
                )
                .to_string());
            };
            self.app.select_reasoning_effort(self.transport, level)?;
            return Ok(None);
        }
        let Some(selector) = model_selector_arg(args)? else {
            self.app.open_overlay(UiOverlay::ModelPicker);
            return Ok(None);
        };
        self.app.select_model(self.transport, selector, selector)?;
        Ok(None)
    }

    fn setup_action(&mut self, args: &[String]) -> CommandResult {
        match args.first().map(String::as_str) {
            Some("privacy") => {
                self.app.open_privacy_settings();
                Ok(None)
            }
            None | Some("show" | "open") => {
                self.app.open_overlay(UiOverlay::SetupGuide);
                Ok(None)
            }
            Some("status") => {
                self.app.refresh_setup_guide();
                Ok(Some(self.app.setup_guide.status_text()))
            }
            Some("dismiss" | "hide") => self.app.dismiss_setup_guide().map(Some),
            Some("reset" | "show-again") => self.app.reset_setup_guide_dismissal().map(Some),
            _ => Err(burin_tui_util::localization::translate(
                "Usage: /setup [status|privacy|dismiss|reset]",
            )
            .to_string()),
        }
    }

    fn doctor_report(&self) -> String {
        let mut lines = vec![
            burin_tui_util::localization::translate("Burin doctor").to_string(),
            burin_tui_util::localized_format!("Project: {}", self.app.project_root),
            burin_tui_util::localized_format!(
                "Session: {}",
                self.app
                    .session_id
                    .as_deref()
                    .unwrap_or(burin_tui_util::localization::translate("not started"))
            ),
            burin_tui_util::localized_format!(
                "Custom commands: {} loaded",
                self.app.custom_commands.len()
            ),
        ];

        if self.app.startup_diagnostics.is_empty() {
            lines.push(
                burin_tui_util::localization::translate("Startup diagnostics: none").to_string(),
            );
        } else {
            lines.push(burin_tui_util::localized_format!(
                "Startup diagnostics: {}",
                self.app.startup_diagnostics.len()
            ));
            lines.extend(
                self.app
                    .startup_diagnostics
                    .iter()
                    .map(|message| format!("- {message}")),
            );
        }

        lines.push(burin_tui_engine::loopback_status_line());
        lines.extend(self.app.cancelled_prompt_receipts.diagnostic_lines());
        lines.push(String::new());
        lines.push(burin_tui_util::localization::translate("Related commands: /settings, /debug, /stats, /env profile doctor, /env sync doctor, /worktree-prune").to_string());
        lines.join("\n")
    }

    fn guard_action(&mut self, args: &[String]) -> CommandResult {
        let action = args.first().map(String::as_str).unwrap_or("status");
        match action {
            "status" | "inspect" => {
                let local = session_config::guard_status(&session_config::load());
                let harn_status = run_native_harn_command(
                    &self.app.project_root,
                    vec!["guard".to_string(), "status".to_string()],
                    false,
                )?;
                Ok(Some(format!("{local}\n\n{harn_status}")))
            }
            "mode" | "model" | "off" | "disable" => {
                Ok(Some(session_config::run_guard_config_command(args)?))
            }
            "list" | "catalog" => Ok(Some(run_native_harn_command(
                &self.app.project_root,
                vec![
                    "guard".to_string(),
                    "list".to_string(),
                    "--catalog".to_string(),
                ],
                false,
            )?)),
            "install" => {
                if !args.iter().any(|arg| arg == "--accept-license") {
                    return Err(burin_tui_util::localization::translate(
                        "Usage: /guard install [model] --accept-license [--force]",
                    )
                    .to_string());
                }
                let mut native_args = vec!["guard".to_string(), "install".to_string()];
                if args
                    .get(1)
                    .is_some_and(|model| !model.starts_with("--") && !model.trim().is_empty())
                {
                    native_args.push(args[1].clone());
                    native_args.extend(args[2..].iter().cloned());
                } else {
                    native_args.push(session_config::DEFAULT_GUARD_MODEL.to_string());
                    native_args.extend(args[1..].iter().cloned());
                }
                Ok(Some(run_native_harn_command(
                    &self.app.project_root,
                    native_args,
                    false,
                )?))
            }
            "remove" => {
                let Some(model) = args.get(1).filter(|model| !model.trim().is_empty()) else {
                    return Err(burin_tui_util::localization::translate(
                        "Usage: /guard remove <model>",
                    )
                    .to_string());
                };
                Ok(Some(run_native_harn_command(
                    &self.app.project_root,
                    vec!["guard".to_string(), "remove".to_string(), model.clone()],
                    false,
                )?))
            }
            "verify" => Ok(Some(run_native_harn_command(
                &self.app.project_root,
                vec!["guard".to_string(), "status".to_string()],
                false,
            )?)),
            _ => Err(session_config::guard_usage()),
        }
    }
}

/// Shared `/cancel`/`/clear` stand-down wording. Warns gently when cancel could
/// not reach harn instead of leaking the wire error.
fn stand_down_prefix(outcome: &InterruptOutcome) -> String {
    let mut notice = if outcome.parked_prompt_withdrawn && !outcome.turn_was_active {
        burin_tui_util::localization::translate("Cancelled the message before it was sent.")
            .to_string()
    } else {
        match (outcome.turn_was_active, outcome.cancel_delivered) {
            (true, true) => {
                burin_tui_util::localization::translate("Cancelled the running turn.").to_string()
            }
            (true, false) => burin_tui_util::localization::translate(
                "Stopped the turn here; the agent may still be finishing in the background.",
            )
            .to_string(),
            // Only a pending approval was in flight (no running turn).
            (false, _) => {
                burin_tui_util::localization::translate("Dismissed the pending approval.")
                    .to_string()
            }
        }
    };
    if let Some(command) = &outcome.discarded_deferred_command {
        notice.push_str(&burin_tui_util::localized_format!(
            " Discarded queued {command}.",
            command = command
        ));
    }
    notice
}

fn format_custom_commands_help(
    custom_commands: &[burin_tui_commands::CustomSlashCommand],
    query: &str,
) -> Option<String> {
    let query = query.trim();
    let commands: Vec<_> = custom_commands
        .iter()
        .filter(|command| query.is_empty() || custom_command_matches_help(command, query))
        .collect();
    if commands.is_empty() {
        return None;
    }

    let mut lines = Vec::new();
    if query.is_empty() {
        lines.push(
            burin_tui_util::localization::translate(
                "Custom commands (.burin/.opencode/.claude commands):",
            )
            .to_string(),
        );
    } else {
        lines.push(burin_tui_util::localized_format!(
            "Custom commands matching \"{query}\" (.burin/.opencode/.claude commands):",
            query = query
        ));
    }

    for command in commands {
        let usage = match &command.argument_hint {
            Some(hint) if !hint.is_empty() => format!("{} {}", command.name, hint),
            _ => command.name.clone(),
        };
        let mut labels = vec![command.scope.label().to_string()];
        labels.extend(burin_tui_commands::command_metadata_labels(command));
        lines.push(format!(
            "  {:<28} {} [{}]",
            usage,
            command.summary,
            labels.join("; ")
        ));
    }

    Some(lines.join("\n"))
}

fn custom_command_matches_help(
    command: &burin_tui_commands::CustomSlashCommand,
    query: &str,
) -> bool {
    let terms: Vec<_> = query
        .split_whitespace()
        .map(|term| term.trim_start_matches('/').to_ascii_lowercase())
        .filter(|term| !term.is_empty())
        .collect();
    if terms.is_empty() {
        return true;
    }

    let mut haystack = format!(
        "{} {} {} {} {}",
        command.name,
        command.name.trim_start_matches('/'),
        command.summary,
        command.scope.label(),
        command.argument_hint.as_deref().unwrap_or("")
    )
    .to_ascii_lowercase();
    for label in burin_tui_commands::command_metadata_labels(command) {
        haystack.push(' ');
        haystack.push_str(&label.to_ascii_lowercase());
    }

    terms.iter().all(|term| haystack.contains(term))
}
