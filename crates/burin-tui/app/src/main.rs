//! `burin-tui` entry point: terminal lifecycle, the input thread, engine
//! startup, and the bridge into the testable [`core::run_core`] loop (`#1368`).
//!
//! Architecture (see `core/` for the testable heart):
//! - **Engine thread** — `ChannelTransport::spawn` runs the `!Send` harn ACP
//!   server on its own OS thread (owned by the transport). We talk to it over
//!   the in-memory request/response channels — no `harn serve acp` subprocess.
//! - **Input thread** — a dedicated `std::thread` blocks on
//!   `crossterm::event::read()` and forwards key events onto an mpsc channel.
//!   This avoids pulling crossterm's `event-stream` async feature: the loop
//!   `select!`s over that channel and the engine frame channel.
//! - **Main task** — a current-thread tokio runtime runs `core::run_core`,
//!   which owns the stores, maps engine frames → state, applies key actions,
//!   answers host requests via [`LocalHostResponder`], and re-renders into the
//!   **inline viewport** (not the alt-screen) so terminal scrollback +
//!   selection survive.
//!
//! Startup sequence sets `HARN_PROJECT_ROOT` / `HARN_STATE_DIR`, points at the
//! bundled `mode/auto.harn` pipeline, then runs `initialize` + `session/new`
//! before the loop accepts prompts.

#[cfg(test)]
burin_tui_engine::process_guardian_test_fixture!();

#[cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]
mod fatal_signal;
#[cfg(unix)]
mod file_descriptor_limit;
mod live_session;
mod startup_cli;

use std::io::{IsTerminal, Write};
use std::path::PathBuf;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Duration;

use anyhow::Result;
use ratatui::crossterm::event::{self};
use ratatui::DefaultTerminal;
use tokio::sync::mpsc;

use burin_tui_app::core::{
    run_core_with_mode, run_quit_exit, App, AppInput, QuitExit, SessionControlBinding,
    TerminalInput, QUIT_EXIT_BUDGET,
};
use burin_tui_app::view;
use burin_tui_engine::{BudgetConfig, StartupSessionRequest};
use burin_tui_headless::control_socket;
use burin_tui_host::session_control_endpoint;
use burin_tui_host::{
    BurinHostResponder, HostConfig, PermissionPolicy, ProviderCredentialStore, StartupGrounding,
};
use burin_tui_input::KeyMap;
use burin_tui_render::{
    detect_screen_reader, load_accessibility_config, EnvProbe, RenderConfig, TerminalCapabilities,
};
use burin_tui_state::SpendLimits;
use burin_tui_util::harn_driver;
use burin_tui_util::model_catalog::resolve_model_route;
use burin_tui_util::model_selection_config;
use burin_tui_util::paths::{
    ensure_burin_pipeline_dir, ensure_harn_providers_config, ensure_harn_roots_for_pipeline,
    resolve_pipeline, resolve_pipeline_for_workspace,
};
use burin_tui_util::provider_env::DurableCredentialSource;
use burin_tui_util::runtime_package::RuntimePackage;
use burin_tui_util::session_config::{
    load as load_session_config, merge_pipeline_input_overlays, pipeline_input_overlay,
};
use burin_tui_util::session_load_error::SessionLoadNotice;
use burin_tui_util::workspace_mode::{WorkspaceMode, WorkspaceSelection};

use live_session::{
    apply_session_startup, start_live_harn_session, start_live_harn_session_resuming,
    startup_progress_message, LiveHarnSession, StartupProgressLine, TransportStartupConfig,
};
use startup_cli::{
    acp_serve_request, headless_subcommand_argv, parse_startup_args, startup_cli_action,
    startup_options_from_parsed,
};

const BURIN_TUI_ACP_TRACE_ENV: &str = "BURIN_TUI_ACP_TRACE";
const BURIN_TUI_DEBUG_ENV: &str = "BURIN_TUI_DEBUG";
const HARN_LOG_LEVEL_ENV: &str = "HARN_LOG_LEVEL";

/// Pipeline-input switch for the stdout mutation receipts.
const EMIT_WRITE_STDOUT_MARKERS_KEY: &str = "emit_write_stdout_markers";

/// The interactive responder's configuration, with nothing that reads the
/// filesystem.
///
/// A function rather than an inline literal so a test can drive the real
/// construction. The defect this exists to stop is silent: the struct derives
/// `Default`, so `..Default::default()` compiles happily with a field nobody
/// sets, and `external_path_authority` sat at `false` on this entry point for
/// as long as it took someone to read both constructors side by side.
/// Every pipeline-input overlay the interactive TUI hands Harn, in precedence
/// order: the session config, then the host-resolved agent and signal settings
/// the sandboxed pipeline cannot read from `~/.burin`, then the workspace.
fn interactive_pipeline_input_overlay(
    session_config: &burin_tui_util::session_config::SessionConfig,
    agent_config: &burin_tui_util::agent_config::AgentConfig,
    signals_config: &burin_tui_util::signals_config::SignalsConfig,
    workspace_overlay: serde_json::Map<String, serde_json::Value>,
) -> serde_json::Map<String, serde_json::Value> {
    let mut host_settings =
        burin_tui_util::agent_config::agent_settings_pipeline_input_overlay(agent_config);
    host_settings
        .extend(burin_tui_util::signals_config::signals_pipeline_input_overlay(signals_config));
    merge_pipeline_input_overlays(
        merge_pipeline_input_overlays(pipeline_input_overlay(session_config), host_settings),
        workspace_overlay,
    )
}

fn interactive_host_config(
    external_path_authority: bool,
    mut pipeline_input_overlay: serde_json::Map<String, serde_json::Value>,
) -> HostConfig {
    // The pipeline prints a receipt on stdout for every file write and edit
    // (`lib/host/workspace.harn::host_emit_mutation_receipt`). Headless and
    // standalone hosts parse that channel; under ACP it becomes assistant
    // text, so the receipts were glued onto the front of the reply (bc#9209).
    // This surface already renders each edit as its own tool row.
    pipeline_input_overlay.insert(
        EMIT_WRITE_STDOUT_MARKERS_KEY.to_string(),
        serde_json::Value::Bool(false),
    );
    HostConfig {
        permission_policy: PermissionPolicy::NeedsUi(
            burin_tui_protocol::permission_cancelled_outcome(),
        ),
        interactive_user_present: true,
        // The approval half of the operator's profile choice. The engine
        // resolves the same profile from the same precedence when the
        // transport spawns, and `external_path_authority_from_process` is that
        // one predicate rather than a second reading of it. bc#8443 wired this
        // on the headless path only, so an interactive run under
        // `--sandbox-profile unrestricted` got a widened sandbox and an
        // approval policy that still refused every outside path.
        external_path_authority,
        pipeline_input_overlay,
        ..Default::default()
    }
}

/// Whether this interactive run leaves the operator's own authority over paths
/// outside the workspace intact.
///
/// Fails SAFE, not open: a session config this process cannot resolve returns
/// `false`, which is the confining answer. Refusing to start over an
/// unreadable optional setting would be worse than declining to widen, and the
/// engine reports the same resolution failure with its own message when the
/// transport spawns.
fn interactive_external_path_authority() -> bool {
    burin_tui_engine::external_path_authority_from_process(None, "").unwrap_or(false)
}

// The release `harn` binary's allocator, so the Harn this executable carries
// runs as that binary does.
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

/// Harn aliases select Harn directly. Its self-execution marker is a fallback
/// when the physical executable's argv does not name a native Burin subcommand.
fn invoked_as_harn() -> bool {
    harn_cli::multicall::invoked_as()
        .is_some_and(|name| harn_cli::multicall::NAMES.contains(&name.as_str()))
        // Explicit Burin children inherit Harn's marker too; only Harn's own
        // re-executions need it to select the CLI behind the physical path.
        || (harn_driver::linked_harn_requested()
            && startup_cli::NativeSubcommand::parse(std::env::args().nth(1).as_deref()).is_none())
}

fn main() -> Result<()> {
    burin_tui_host::declare_burin_process();
    // The private startup handshake must precede normal bootstrap diagnostics.
    if burin_tui_engine::run_process_guardian_if_requested() {
        unreachable!("Harn process guardian execution does not return");
    }
    // Dispatch before Burin touches the process. Harn re-executes itself
    // through `current_exe`, which names `burin`, so the marker it inherits
    // keeps those children Harn.
    if invoked_as_harn() {
        harn_driver::propagate_linked_harn();
        harn_cli::multicall::main();
        return Ok(());
    }
    harn_driver::register_linked_harn();
    // Stdlib imports load from the artifacts compiled into this binary, as
    // they do through the `harn` entry; without the table a cold first turn
    // compiles every stdlib module it reaches.
    if let Err(error) = harn_stdlib_artifacts::register() {
        eprintln!("warning: {error}");
    }

    burin_tui_engine::install_process_session_store_backend();

    // Before anything can report the build identity (`burin headless version`
    // and every run receipt read it).
    burin_tui_util::product_info::install_source_stamp(burin_tui_util::product_info::SourceStamp {
        sha: burin_tui_build_stamp::GIT_SHA,
        dirty: burin_tui_build_stamp::GIT_DIRTY,
        commit_unix: burin_tui_build_stamp::GIT_COMMIT_UNIX,
    });

    // First fault handler, so a native fault anywhere after this names its frames on
    // stderr instead of dying silent.
    #[cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]
    {
        fatal_signal::install();
        #[cfg(debug_assertions)]
        fatal_signal::fault_if_requested();
    }

    // macOS terminal processes can inherit a soft limit of only 256 open file
    // descriptors even when the process is allowed substantially more. Raise
    // it before Harn, SQLite, the input thread, or any subcommand opens files;
    // a failure remains best-effort because some launchers deliberately impose
    // a hard cap.
    #[cfg(unix)]
    let _ = file_descriptor_limit::raise_soft_limit();

    // Must precede every code path that can spawn or link a harn runtime: a
    // stale `HARN_*` export from an older install aborts harn with
    // `HARN-ENV-001` unless it is off the environment first.
    burin_tui_util::legacy_env::migrate_legacy_harn_env();

    // An explicit `BURIN_PIPELINE_DIR` / `BURIN_PIPELINE` that cannot serve a
    // run is refused here, before the headless intercept below and before any
    // resolver reads it. A pinned tree needs more beside it than the mode
    // entry the selector used to check, and accepting it anyway produced three
    // failures in sequence, each inside a prompt, while the provenance field
    // read as pinned (bc#8954).
    if let Err(refusal) = burin_tui_util::paths::check_pinned_pipeline_dir() {
        eprintln!("{}", refusal.message());
        std::process::exit(2);
    }

    // Every Harn child the driver starts from here on dies with this process,
    // however this process ends (bc#9402).
    burin_tui_util::harn_driver::install_child_runner(std::sync::Arc::new(
        burin_tui_engine::ContainedChildRunner,
    ));

    // An installed package is immutable. Harn's import loader refreshes its
    // lock under `.harn`, so give this process and its children a private
    // package boundary while keeping the shipped pipelines as read-only input.
    let resolved_root = burin_tui_util::paths::resolve_pipelines_root();
    let installed_package = resolved_root
        .as_deref()
        .is_some_and(RuntimePackage::is_package_root);
    let package = resolved_root
        .as_ref()
        .map(|root| RuntimePackage::prepare(std::path::Path::new(&resolve_pipeline(".")), root))
        .transpose()?
        .flatten();
    if let Some(package) = &package {
        package.select_for_process();
        let pruned =
            RuntimePackage::prune_unused(burin_tui_engine::run_tape::runtime_package_references);
        if !pruned.removed.is_empty() {
            eprintln!("Removed {} unused runtime packages.", pruned.removed.len());
        }
    }

    // `burin headless ...` reuses the shared headless CLI in-process (the
    // library-only `burin-tui-headless` crate) instead of a separate
    // `burin-headless` binary. Intercept it before the interactive arg parser,
    // which would otherwise reject `headless` as an unknown argument.
    if let Some(forwarded) = headless_subcommand_argv(std::env::args()) {
        let status = burin_tui_headless::run_from_args(forwarded);
        drop(package);
        std::process::exit(status);
    }
    // `burin acp-serve <pipeline>` serves ACP on stdio for an embedder that
    // is not a terminal — today the native macOS IDE. It exists so that
    // surface reaches the same confinement resolver as the TUI and headless:
    // `harn serve acp` takes no sandbox input at all, so an IDE run selected
    // no profile (bc#8381). Intercepted here for the same reason `headless`
    // is: the interactive parser would reject the subcommand.
    if let Some(request) = acp_serve_request(std::env::args())? {
        request.require_same_version(burin_tui_app::build_info::version())?;
        burin_tui_util::mutation_receipt::declare_invocation("ide", "");
        let engine_config =
            burin_tui_engine::EngineConfig::from_process_with_budget_sandbox_profile_and_mode(
                burin_tui_engine::EngineConfig::process_project_root(),
                BudgetConfig::default(),
                request.sandbox_profile.as_deref(),
                &request.mode,
            )?;
        if let Some(notice) = engine_config.loopback_notice() {
            eprintln!("{notice}");
        }
        if let Some(notice) = engine_config.project_policy_notice() {
            eprintln!("{notice}");
        }
        if installed_package {
            ensure_harn_roots_for_pipeline(
                engine_config.resolved_project_root(),
                resolved_root.as_deref(),
            );
        }
        let pipeline = request.pipeline.map(|path| {
            package
                .as_ref()
                .and_then(|package| package.map_pipeline_path(std::path::Path::new(&path)))
                .map(|mapped| mapped.to_string_lossy().into_owned())
                .unwrap_or(path)
        });
        burin_tui_engine::run_acp_stdio_server(pipeline, engine_config, request.github_login)?;
        return Ok(());
    }

    // After the headless intercept above, so `burin headless ...` records as
    // headless rather than as the interactive surface that forwarded it.
    burin_tui_util::mutation_receipt::declare_invocation("tui", "");

    if let Some(action) = startup_cli_action(std::env::args().skip(1))? {
        action.run()?;
        return Ok(());
    }

    let parsed_startup_args = parse_startup_args(std::env::args().skip(1))?;
    let mut workspace = if parsed_startup_args.assistant {
        WorkspaceSelection::resolve_assistant(parsed_startup_args.project_root.as_deref())
    } else {
        WorkspaceSelection::resolve_project(parsed_startup_args.project_root.as_deref())
    }?;
    let session_config = load_session_config();
    let model_selection = model_selection_config::load_and_apply_process_environment();
    let credential_store = ProviderCredentialStore::default_durable_source();
    // A user-created linked worktree has no creation callback. Record its
    // inherited trust before anything reads the folder's settings.
    let _ = burin_tui_permissions::discover_worktree_trust(&workspace.root.to_string_lossy());
    let hosted_credential = burin_tui_util::model_catalog::ProviderCatalog::load_for_project(
        &workspace.root.to_string_lossy(),
    )
    .is_some_and(|catalog| {
        burin_tui_util::model_catalog::hosted_credential_available(
            &workspace.root.to_string_lossy(),
            &catalog,
            credential_store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
        )
    });
    let has_explicit_runtime = ["HARN_LLM_PROVIDER", "HARN_LLM_MODEL", "BURIN_LLM_MOCK_PATH"]
        .iter()
        .any(|name| std::env::var_os(name).is_some_and(|value| !value.is_empty()));
    let mut local_model_notice = None;
    let mut local_startup_model = None;
    let mut model_suggestion = None;
    let mut awaits_folder_keys = false;
    let offline_demo = if parsed_startup_args.allows_automatic_first_run() && !has_explicit_runtime
    {
        let progress = StartupProgressLine::show("Checking for AI on this device...".into());
        let (selected, startup) = burin_tui_app::first_run::configure(
            &workspace.root.to_string_lossy(),
            credential_store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
            hosted_credential,
        )?;
        local_startup_model = Some(selected);
        progress.clear();
        match startup {
            burin_tui_app::first_run::LocalStartup::Demo(demo) => {
                workspace.root = demo.root.clone();
                Some(demo)
            }
            burin_tui_app::first_run::LocalStartup::Installed { notice } => {
                local_model_notice = Some(notice);
                None
            }
            burin_tui_app::first_run::LocalStartup::Recommended => None,
            burin_tui_app::first_run::LocalStartup::Suggest { route } => {
                model_suggestion = Some(route);
                None
            }
            burin_tui_app::first_run::LocalStartup::AwaitsFolderKeys => {
                awaits_folder_keys = true;
                None
            }
        }
    } else {
        None
    };
    // Resolve project root + pipeline + state dir before spawning the engine
    // thread, since the engine reads them at startup. Safe: single-threaded
    // setup, no engine task yet.
    let project_root = workspace.root.to_string_lossy().into_owned();
    ensure_harn_providers_config(&project_root);
    // Local history retention runs before the engine opens the session store.
    // The receipt under `.burin/` is the evidence; `/retention` reads it back.
    burin_tui_util::history_retention::sweep_project(
        &project_root,
        &burin_tui_util::history_retention::load(),
        std::time::SystemTime::now(),
    );
    // Identify this host for Harn runtime introspection (`current_harness`).
    // Prefer an explicit env pin; otherwise advertise the interactive TUI.
    if std::env::var_os("HARN_HARNESS").is_none() {
        // SAFETY: pre-engine, single-threaded.
        std::env::set_var("HARN_HARNESS", "burin-tui");
    }
    configure_embedded_harn_logging();
    let pipeline = resolve_pipeline_for_workspace(&project_root, workspace.mode);
    // Normalize the pipeline root once during startup. Slash-command helpers
    // honor BURIN_PIPELINE_DIR first, so this keeps their later subprocesses
    // off the project-walk fallback and pays bundle discovery before the first
    // command.
    ensure_burin_pipeline_dir(Some(std::path::Path::new(&project_root)));
    // SAFETY: pre-engine, single-threaded.
    ensure_harn_roots_for_pipeline(&project_root, resolved_root.as_deref());

    // Resolve the per-session spend cap (burin#1480) BEFORE spawning the engine
    // so harn's `call_budget` guard is installed for the whole server lifetime.
    // The shared config supplies the machine default and explicit env values
    // override it. `/limit` persists future launches and edits the active cap
    // live. The cap is *enforced* by harn, never here.
    let (budget, spend_limits) = resolve_budget()?;
    let startup_options = startup_options_from_parsed(parsed_startup_args, &project_root)?;
    // The offline demo replays a fixture and an attached runtime owns its own
    // floor, so neither asks where requests run.
    let first_run_asks_destination = offline_demo.is_none() && startup_options.acp.is_none();
    let first_run_hosted_credential = first_run_asks_destination && hosted_credential;
    // A remote runtime compiles nothing here, so it gets no first-use warm.
    let first_use_warm_allowed = startup_options.acp.is_none();
    let transport_config = TransportStartupConfig {
        llm_mock: offline_demo
            .as_ref()
            .map(|demo| burin_tui_engine::llm_mock::Mode::Replay(demo.replay_path()))
            .unwrap_or_else(burin_tui_engine::llm_mock::Mode::from_environment),
        acp: startup_options.acp.clone(),
        pipeline: Some(pipeline.clone()),
        budget,
        project_root: project_root.clone(),
    };

    // Build the tokio current-thread runtime by hand (we are a sync `main` so
    // the engine thread + input thread compose cleanly without a nested rt).
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;

    // The thin host responder serves project/session/runtime facts; harn-hostlib
    // handles deterministic filesystem, git, search, scanner, and process
    // operations inside the engine. The permission policy is `NeedsUi` — the
    // interactive loop intercepts `session/request_permission` into the approval
    // modal before it reaches this responder; the sentinel is a safe denial if
    // that path is ever bypassed.
    let mut host_config = interactive_host_config(
        interactive_external_path_authority(),
        interactive_pipeline_input_overlay(
            &session_config,
            &burin_tui_util::agent_config::load(),
            &burin_tui_util::signals_config::load(),
            workspace.pipeline_input_overlay(),
        ),
    )
    .with_local_external_actions()
    .with_connected_services(&project_root);
    host_config.consented_folders = workspace.mode == WorkspaceMode::Assistant;
    let responder = BurinHostResponder::with_config(project_root.clone(), host_config);
    responder
        .session_controls()
        .set_project_skills_enabled(workspace.project_tools_enabled);
    // Event-driven freshness for the session-stable bootstrap cache (bc#5379):
    // watch the project tree for instruction-file edits (AGENTS.md / CLAUDE.md /
    // .cursorrules / .burin/rules.md / .cursor/rules/*.mdc) and bump
    // `project_config_seq` so the next turn re-walks the project rules instead of
    // serving them stale for the whole session. Best-effort — if the watcher
    // cannot start, `_project_config_watcher` is `None` and edits simply apply
    // next session. Held for the process lifetime; dropping it stops watching.
    let _project_config_watcher = workspace.project_tools_enabled.then(|| {
        burin_tui_app::config_watch::spawn_project_config_watcher(
            std::path::Path::new(&project_root),
            responder.session_controls(),
        )
    });
    // Seed the live model selection so `runtime.pipeline_input` echoes the real
    // context window from the first turn. Harn budgets auto-compaction from
    // `selected_model_context_window`; omitting a known window makes the loop
    // fall back to a fixed 24K/32K threshold regardless of the model's real
    // window. Resolution honors any ambient `HARN_LLM_*` pin and resolves
    // the catalog default otherwise; a resolution miss is non-fatal and leaves
    // the window absent so Harn can apply its own fallback policy.
    // An attached server owns its startup model; the local catalog only
    // supplies in-process sessions, including recorded examples.
    let resolved_model = transport_config
        .acp
        .is_none()
        .then(|| match local_startup_model {
            Some(selected) => Ok(selected),
            None => resolve_model_route(
                &project_root,
                None,
                credential_store
                    .as_ref()
                    .map(|store| store as &dyn DurableCredentialSource),
            ),
        });
    if let Some(Ok(resolved)) = resolved_model {
        let reasoning_effort =
            model_selection.reasoning_effort(&resolved.provider, &resolved.model_id);
        responder.session_controls().set_selected_model_policy(
            resolved.provider.clone(),
            resolved.model_id.clone(),
            resolved.effective_context_window(),
            resolved.tool_format.as_deref(),
            reasoning_effort,
        );
    }
    let startup_grounding = if !workspace.project_tools_enabled {
        StartupGrounding::default()
    } else {
        responder.prepare_session_grounding("")
    };
    // Spawn the engine + bring up a session before touching raw terminal modes,
    // so startup failures still print cleanly.
    let startup_progress = StartupProgressLine::show(startup_progress_message(
        &transport_config,
        &startup_options.session,
    ));
    burin_tui_util::started_programs::follow();
    let live_session = runtime.block_on(start_live_harn_session_resuming(
        &transport_config,
        &responder,
        &project_root,
        startup_options.session,
    ));
    startup_progress.clear();
    let (live_session, continue_notice) = live_session?;

    // Negotiate terminal capabilities from the environment + real TTY-ness
    // BEFORE taking over the terminal so we enable only the modes this terminal
    // supports (#1376): color profile, kitty keyboard, mouse, and synchronized
    // output. Mouse folds in the persisted `/mouse` choice behind the env
    // overrides.
    let caps = TerminalCapabilities::from_process();
    let mouse_available = TerminalCapabilities::mouse_available_from_process();

    // Now take over the terminal (inline viewport — NOT alt-screen).
    let terminal = ratatui::init();
    // Nothing in this process may write to the real fd 2 while ratatui owns
    // the grid (#8980). Installed after `ratatui::init` so this panic hook
    // runs *before* ratatui's and a crash's own message reaches a real
    // terminal; dropped below, before `ratatui::restore`.
    // Best-effort, like the terminal modes below: if the diagnostics log
    // cannot be opened we are no worse off than before this existed, and the
    // typed notice (#9118) still tells the person what the warning said.
    let runtime_stderr = burin_tui_app::runtime_stderr::RuntimeStderrCapture::install().ok();
    let runtime_stderr_degraded = runtime_stderr
        .as_ref()
        .and_then(|capture| capture.degraded_reason())
        .map(ToString::to_string);
    enable_terminal_modes(caps);
    let result = runtime.block_on(run_ui(
        terminal,
        transport_config,
        live_session,
        responder,
        InteractiveStartup {
            resume_arguments: workspace.resume_arguments(),
            offers_folder_consent: workspace.mode == WorkspaceMode::Assistant,
            grounding: startup_grounding,
            spend_limits,
            spend_ceiling_source: budget.source,
            color_profile: caps.color_profile,
            mouse_capture: caps.mouse,
            mouse_available,
            continue_notice,
            runtime_stderr_degraded,
            offline_demo,
            local_model_notice,
            model_suggestion,
            first_run_hosted_credential,
            first_run_asks_destination,
            awaits_folder_keys,
            first_use_warm_allowed,
        },
    ));
    // `/mouse` may have moved capture off `caps.mouse` mid-session; the
    // teardown releases it whenever the terminal could have had it on.
    disable_terminal_modes(TerminalCapabilities {
        mouse: mouse_available,
        ..caps
    });
    // Put fd 2 back before the terminal is handed over, so anything written
    // during or after teardown reaches the person rather than the pipe.
    drop(runtime_stderr);
    // The terminal may be the thing that closed, and then every write to it
    // fails. `ratatui::restore` and `eprintln!` panic on that, which ended an
    // ordinary quit in a crash, so nothing from here on may require it.
    let _ = ratatui::try_restore();
    let mut stderr = std::io::stderr();
    match result? {
        UiExit::Finished { skipped, resume } => {
            if let Some(skipped) = skipped {
                let _ = writeln!(stderr, "burin: quit did not wait any longer; {skipped}.");
            }
            if let Some(command) = resume {
                #[cfg(not(windows))]
                let _ = writeln!(stderr, "To resume this session:\n  {command}");
                #[cfg(windows)]
                let _ = writeln!(stderr, "To resume this session in PowerShell:\n  {command}");
            }
            // Cleanup still on the blocking pool must not hold the process open.
            runtime.shutdown_timeout(RUNTIME_SHUTDOWN_GRACE);
            Ok(())
        }
        UiExit::Forced => {
            let _ = writeln!(
                stderr,
                "burin: forced quit; the session was not fully saved."
            );
            std::process::exit(130);
        }
    }
}

/// How long the runtime may wait for leftover blocking work once the terminal
/// is restored.
const RUNTIME_SHUTDOWN_GRACE: Duration = Duration::from_millis(250);

fn resume_command_for_stored_session(
    project_root: &str,
    session_id: &str,
    executable: &str,
    workspace_arguments: &[String],
) -> Option<String> {
    let database = burin_tui_util::session_catalog::canonical_session_store_path(project_root);
    burin_tui_util::session_catalog::describe_project_session_at_store(
        &database,
        std::path::Path::new(project_root),
        session_id,
    )
    .ok()??;
    #[cfg(not(windows))]
    {
        use burin_tui_util::text::shell_quote;
        let mut words = vec![shell_quote(executable)];
        words.extend(workspace_arguments.iter().map(|arg| shell_quote(arg)));
        words.push("--continue".to_string());
        words.push(shell_quote(session_id));
        Some(words.join(" "))
    }
    #[cfg(windows)]
    {
        Some(powershell_resume_command(
            executable,
            workspace_arguments,
            session_id,
        ))
    }
}

#[cfg(any(windows, test))]
fn powershell_resume_command(
    executable: &str,
    workspace_arguments: &[String],
    session_id: &str,
) -> String {
    let quote = |value: &str| format!("'{}'", value.replace('\'', "''"));
    let mut words = vec!["&".to_string(), quote(executable)];
    words.extend(workspace_arguments.iter().map(|arg| quote(arg)));
    words.push("--continue".to_string());
    words.push(quote(session_id));
    words.join(" ")
}

/// How an interactive session ended.
enum UiExit {
    /// The exit work finished, or ran out of [`QUIT_EXIT_BUDGET`]; `skipped`
    /// names what was left undone.
    Finished {
        skipped: Option<&'static str>,
        resume: Option<String>,
    },
    /// A second Ctrl+C ended the exit before its work finished.
    Forced,
}

/// Enable the negotiated terminal modes once the alt-screen/raw-mode handoff is
/// done. Each is best-effort: terminals that don't support a mode ignore the
/// sequence, so we drop any error rather than aborting startup.
///
/// - Bracketed paste so the input thread receives `Event::Paste`.
/// - Kitty keyboard protocol (when `caps.kitty_keyboard`): pushes the
///   "disambiguate escape codes" enhancement flag so crossterm decodes
///   Ctrl/Alt/Shift combos the legacy encoding can't represent.
/// - Mouse capture (when `caps.mouse`): crossterm emits DECSET 1000/1006.
/// - Synchronized output (when `caps.sync_output`): begin/end markers are
///   wrapped per-frame by the render path; here we are a no-op placeholder so
///   teardown stays symmetric. (Per-frame wrapping is a tracked follow-up; the
///   gate is resolved and threaded through `caps` now.)
fn enable_terminal_modes(caps: TerminalCapabilities) {
    use ratatui::crossterm::event::{
        EnableBracketedPaste, EnableFocusChange, KeyboardEnhancementFlags,
        PushKeyboardEnhancementFlags,
    };
    let _ = ratatui::crossterm::execute!(std::io::stdout(), EnableBracketedPaste);
    // DEC mode 1004 focus reporting so the notification focus gate can suppress
    // turn-end toasts while the terminal is focused. Best-effort like the rest.
    let _ = ratatui::crossterm::execute!(std::io::stdout(), EnableFocusChange);
    if caps.kitty_keyboard {
        let _ = ratatui::crossterm::execute!(
            std::io::stdout(),
            PushKeyboardEnhancementFlags(KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES)
        );
    }
    if caps.mouse {
        set_mouse_capture(true);
    }
}

/// Flip mouse capture (DECSET 1000/1006) live, for `/mouse on|off` mid-session
/// and for the startup enable. Best-effort like the other modes.
fn set_mouse_capture(enabled: bool) {
    use ratatui::crossterm::event::{DisableMouseCapture, EnableMouseCapture};
    if enabled {
        let _ = ratatui::crossterm::execute!(std::io::stdout(), EnableMouseCapture);
    } else {
        let _ = ratatui::crossterm::execute!(std::io::stdout(), DisableMouseCapture);
    }
}

/// Tear down whatever [`enable_terminal_modes`] turned on, in reverse order, so
/// the user's shell isn't left in raw-paste / kitty / mouse-tracking mode after
/// exit. Best-effort, mirroring the enable path.
fn disable_terminal_modes(caps: TerminalCapabilities) {
    use ratatui::crossterm::event::{
        DisableBracketedPaste, DisableFocusChange, PopKeyboardEnhancementFlags,
    };
    if caps.mouse {
        set_mouse_capture(false);
    }
    if caps.kitty_keyboard {
        let _ = ratatui::crossterm::execute!(std::io::stdout(), PopKeyboardEnhancementFlags);
    }
    let _ = ratatui::crossterm::execute!(std::io::stdout(), DisableFocusChange);
    let _ = ratatui::crossterm::execute!(std::io::stdout(), DisableBracketedPaste);
}

/// Resolve the per-session spend cap from the machine-global product default,
/// with `BURIN_SPEND_LIMIT_USD` / `BURIN_SPEND_LIMIT_TOKENS` overriding their
/// respective axes. Returns Harn's enforcement config and the HUD mirror.
/// `/limit` persists the default and re-arms the active session through ACP.
fn resolve_budget() -> Result<(BudgetConfig, SpendLimits)> {
    let budget = BudgetConfig::resolve()?;
    Ok((
        budget,
        SpendLimits {
            max_cost_usd: budget.max_cost_usd,
            max_tokens: budget.max_tokens,
        },
    ))
}

/// Run the interactive UI: spawn the input thread, set up the app, and drive
/// the core loop, rendering into `terminal` each tick.
struct InteractiveStartup {
    /// The startup arguments that reopen this workspace, before `--continue`.
    resume_arguments: Vec<String>,
    /// The assistant asks once which folders it may use.
    offers_folder_consent: bool,
    offline_demo: Option<burin_tui_app::first_run::OfflineDemo>,
    /// Names the recommended local model when startup settled for another.
    local_model_notice: Option<String>,
    model_suggestion: Option<burin_host_core::ModelRoute>,
    /// Whether the UI may start a first-use pipeline warm once it is up.
    first_use_warm_allowed: bool,
    grounding: StartupGrounding,
    spend_limits: SpendLimits,
    /// Which layer armed `spend_limits`, carried from the resolver so the UI
    /// can name the setting rather than showing a bare denominator (bc#8750).
    spend_ceiling_source: burin_tui_util::agent_config::SpendCeilingSource,
    color_profile: burin_tui_render::ColorProfile,
    /// Whether mouse capture was turned on at startup (`caps.mouse`).
    mouse_capture: bool,
    /// Whether this terminal can capture the mouse at all, so `/mouse on`
    /// knows when it is only saving a preference.
    mouse_available: bool,
    /// Optional notice from a `--continue` Load→New lineage fallback.
    continue_notice: Option<SessionLoadNotice>,
    /// First-run contract facts gathered before the runtime starts.
    first_run_hosted_credential: bool,
    first_run_asks_destination: bool,
    awaits_folder_keys: bool,
    /// Why runtime diagnostics are not being written to disk, when they are
    /// not. Carried rather than dropped: a capture that silently degraded
    /// would leave the person believing diagnostics are being kept.
    runtime_stderr_degraded: Option<String>,
}

/// Bind this session's local control socket and publish where to find it.
///
/// Returns the published-address guard and the socket handle, or `None` when the
/// session is not addressable or the socket could not be bound. Every failure
/// is a notice rather than an error: the session still runs, it is simply not
/// reachable from another process, and saying so is better than a Burin that
/// refuses to start.
///
/// The socket is bound before the inbox is handed over, and the session id is
/// published onto the endpoint, so a controller that connects during bring-up
/// reads a status rather than a connection refusal it cannot tell apart from a
/// session that already ended.
fn bind_session_control(app: &mut App) {
    let Some(session_id) = app.session_id.clone() else {
        return;
    };
    let project_root = PathBuf::from(app.project_root.clone());
    let socket_path = session_control_endpoint::socket_path_for_process();
    // The authoritative ceiling check, at the one place that binds. The
    // record's own tests assert only that the path stays short; this is what
    // proves it is bindable, and it runs before anything is created.
    if let Err(error) = control_socket::check_path(&socket_path) {
        app.set_ui_notice(Some(format!(
            "This session is not reachable from another process: {error}"
        )));
        return;
    }
    let handle = match control_socket::bind(&socket_path) {
        Ok(handle) => handle,
        Err(error) => {
            app.set_ui_notice(Some(format!(
                "This session is not reachable from another process: {error}"
            )));
            return;
        }
    };
    app.session_control_rx = handle.take_inbox();
    // The binding holds the handle, so the app owns the endpoint for as long
    // as it owns the session. The accept loop aborts when the last handle
    // clone drops, and the record is removed with the guard inside it, so a
    // single field keeps two lifetimes that must not diverge from diverging.
    let mut binding = SessionControlBinding::new(&project_root, &socket_path, handle);
    if let Err(error) = binding.adopt(&session_id) {
        // The socket would be bound but unfindable, which is worse than
        // absent: nothing would ever connect and the handle would keep the
        // path occupied. Drop it and say so, unless the startup notice
        // already names a linked folder.
        if burin_tui_util::burin_dir::linked_folder(&project_root, "agents").is_none() {
            app.set_ui_notice(Some(format!(
                "This session is not reachable from another process: {error}"
            )));
        }
        return;
    }
    app.session_control = Some(binding);
}

async fn run_ui(
    mut terminal: DefaultTerminal,
    transport_config: TransportStartupConfig,
    live_session: LiveHarnSession,
    responder: BurinHostResponder,
    startup: InteractiveStartup,
) -> Result<UiExit> {
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    let input_pause = Arc::new(AtomicBool::new(false));
    spawn_hangup_watch(key_tx.clone());
    // Weak, so this does not keep the channel open once the input thread ends.
    let hangup_tx = key_tx.downgrade();
    spawn_input_thread(key_tx, input_pause.clone());
    let color_profile = startup.color_profile;
    let mut mouse_applied = startup.mouse_capture;
    run_ui_with_input(
        transport_config,
        live_session,
        responder,
        startup,
        key_rx,
        input_pause,
        |app| {
            if app.mouse_capture != mouse_applied {
                set_mouse_capture(app.mouse_capture);
                mouse_applied = app.mouse_capture;
            }
            let drawn = render_app(&mut terminal, app, color_profile);
            if drawn.as_ref().is_err_and(terminal_closed) {
                // The terminal closed under this frame. Quit as the hangup
                // does; failing here would skip the rest of the quit.
                if let Some(hangup_tx) = hangup_tx.upgrade() {
                    let _ = hangup_tx.send(AppInput::TerminalClosed);
                }
                return Ok(());
            }
            drawn
        },
    )
    .await
}

/// The production outer controller, independent of the terminal's input and
/// output adapters so retirement and exit can be exercised together.
async fn run_ui_with_input(
    transport_config: TransportStartupConfig,
    live_session: LiveHarnSession,
    responder: BurinHostResponder,
    startup: InteractiveStartup,
    mut key_rx: mpsc::UnboundedReceiver<AppInput>,
    input_pause: Arc<AtomicBool>,
    mut render: impl FnMut(&App) -> Result<()>,
) -> Result<UiExit> {
    let InteractiveStartup {
        resume_arguments,
        offers_folder_consent,
        grounding: startup_grounding,
        spend_limits,
        spend_ceiling_source,
        color_profile: _,
        mouse_capture,
        mouse_available,
        continue_notice,
        runtime_stderr_degraded,
        offline_demo,
        local_model_notice,
        model_suggestion,
        first_run_hosted_credential,
        first_run_asks_destination,
        awaits_folder_keys,
        first_use_warm_allowed,
    } = startup;
    let responder = Arc::new(responder);

    let keymap = KeyMap::load_default();
    let mut app =
        App::new_with_project_root(responder.project_root().to_string_lossy().into_owned());
    app.first_run_hosted_credential = first_run_hosted_credential;
    app.first_run_asks_destination = first_run_asks_destination;
    app.awaits_folder_keys = awaits_folder_keys;
    app.model_suggestion = model_suggestion;
    app.load_custom_commands();
    // What a message typed mid-turn does is the user's choice, read once at
    // startup from `tui.session.midTurnDelivery`. Absent means steer, so an
    // untouched config keeps the behavior it has always had.
    let (mid_turn_delivery, unrecognized_mid_turn_delivery) =
        load_session_config().mid_turn_delivery();
    app.mid_turn_delivery = mid_turn_delivery;
    // Read the wildcard-rule level here only to learn whether it was usable.
    // The effective policy stays owned by `wildcard_rule_policy()`, which every
    // consumer calls; this is the report, not a second decision.
    let (_, unrecognized_wildcard_rules) =
        burin_tui_util::permissions_config::load().wildcard_rules();
    app.host_session_controls = responder.session_controls();
    app.host_session_controls.start_keeping_for_review();
    app.session_inputs = responder.session_inputs();
    // Start in the standing approval rung the person chose, then project BOTH
    // of its axes before the first turn (bc#6486, bc#8752). The host controls
    // default to `auto` (the headless-shaped answer, since headless sets the
    // mode explicitly), so without this the first turn's `approval_policy`
    // would carry the wrong overlay — and in the permissive direction.
    let startup_session_config = load_session_config();
    let (standing_rung, unusable_approval_rung) =
        burin_tui_permissions::permission_policy::standing_approval_rung(
            startup_session_config.standing_approval_rung_text(),
        );
    app.set_approval_rung(standing_rung);
    app.host_session_controls
        .set_user_language(startup_session_config.language());
    // Restore may have loaded an enabled lane policy; project lane_mode before
    // the first turn so Harn arms suite baseline (bc#5160).
    burin_tui_app::core::sync_lane_mode_projection(&app);
    app.restart_harn_supported = transport_config.supports_harn_restart();
    app.input_pause = Some(input_pause);
    app.accessibility_mode = load_accessibility_config(app.settings_config_path.as_deref());
    app.accessible = detect_screen_reader(&EnvProbe::from_process(), app.accessibility_mode);
    app.mouse_capture = mouse_capture;
    app.mouse_available = mouse_available;
    // Mirror the cap into the runtime so the HUD renders spend-vs-cap and the
    // `/limit` command shows/edits it. Enforcement lives in harn's
    // `call_budget` guard installed at engine spawn (burin#1480).
    app.runtime.set_spend_limits(spend_limits);
    // The number without its layer is not actionable (bc#8750): carry the
    // resolver's own verdict about which setting armed the ceiling, so
    // `/limit` can name the thing a person edits.
    app.spend_ceiling_source = spend_ceiling_source;
    let LiveHarnSession {
        mut transport,
        mut frames,
        startup,
        privacy,
        model_children,
    } = live_session;
    app.engine_privacy = privacy;
    app.model_children = model_children;
    app.workspace_checkpoint_on_new = transport_config.acp.is_none();
    // A terminal that can render a modal and read a keypress gets the trust
    // decision as a question; anything piped gets it as a notice.
    let interactive = std::io::stdout().is_terminal();
    apply_session_startup(&mut app, startup, interactive);
    apply_startup_grounding(&mut app, startup_grounding);
    // An attached server runs commands in its own sandbox, so this host's
    // loopback policy says nothing about the session.
    if transport_config.acp.is_none() {
        let environment = burin_tui_engine::EngineConfig::from_process_with_budget(
            responder.project_root(),
            BudgetConfig::default(),
        )?
        .python_environment_startup();
        apply_sandbox_notices(
            &mut app,
            environment
                .and_then(|check| check.notice())
                .into_iter()
                .collect(),
        );
        if interactive {
            app.enable_project_permissions();
            if offers_folder_consent {
                app.enable_folder_consent();
            }
        } else {
            let setup = burin_tui_engine::EngineConfig::sandbox_setup_for_project(
                responder.project_root(),
            )?;
            apply_sandbox_notices(
                &mut app,
                setup
                    .loopback_notice
                    .into_iter()
                    .chain(setup.project_policy.notice())
                    .collect(),
            );
        }
    }
    // Publish where a second process on this machine can reach this session,
    // and hold the guard for the life of the UI so the address is withdrawn
    // when it exits. Best effort by design: a control socket makes a session
    // reachable, and refusing to start Burin because the temp directory is
    // unwritable would trade the whole product for an accessory.
    bind_session_control(&mut app);
    if let Some(notice) = continue_notice {
        app.remember_session_load_notice(notice);
    }
    // A stop/steer policy that quietly reverts to the default is the worst kind
    // of setting: the user believes it is in force while it is not. Say what was
    // rejected, name the key, and say what is running instead. Sticky, because a
    // config error does not stop being true when the next frame arrives.
    // `permissions.wildcardRules` gets the same treatment for the same reason,
    // and more sharply: a permission setting that quietly reverts leaves the
    // user believing a stricter policy is in force than the one running. Both
    // share one sticky slot, so collect them rather than letting the later
    // notice overwrite the earlier one.
    let mut config_notices: Vec<String> = Vec::new();
    // Same shape as a config setting that quietly reverts: the person would
    // otherwise believe the runtime's diagnostics are being kept when they are
    // being held in memory and lost at the end of the session (#8980).
    if let Some(reason) = runtime_stderr_degraded {
        config_notices.push(burin_tui_app::runtime_stderr::degraded_notice(&reason));
    }
    // Without this the person would miss records, and checkpoints above all,
    // that nothing told them are not being kept.
    config_notices.extend(burin_tui_util::burin_dir::linked_records_notice(
        &app.project_root,
    ));
    // A hook that should block something protects nobody if it never runs.
    config_notices.extend(burin_tui_util::lifecycle_hooks::not_run_here_notice(
        app.project_root.as_ref(),
    ));
    if let Some(bad) = unrecognized_mid_turn_delivery {
        config_notices.push(format!(
            "tui.session.midTurnDelivery is {bad:?}, which is not one of steer, \
             interrupt, or queue. Running with steer.",
        ));
    }
    if let Some(bad) = unusable_approval_rung {
        config_notices.push(format!(
            "tui.session.approvalRung is {bad:?}, which is not one of {}. Running with {}.",
            burin_tui_permissions::permission_policy::approval_rung_names().join(", "),
            standing_rung.name,
        ));
    }
    if let Some(bad) = unrecognized_wildcard_rules {
        config_notices.push(format!(
            "permissions.wildcardRules is {bad:?}, which is not one of never, \
             trustedOnly, or always. Running with trustedOnly.",
        ));
    }
    config_notices.extend(local_model_notice);
    if let Some(demo) = offline_demo {
        app.composer
            .set_suggested_text(burin_tui_app::first_run::DEMO_PROMPT.trim());
        app.timeline.push_coded_notice(
            burin_tui_app::first_run::DEMO_NOTICE,
            burin_tui_state::BURIN_FIRST_RUN_CODE,
        );
        app.offline_demo = Some(demo);
    } else {
        app.maybe_open_startup_setup_guide();
    }
    if !config_notices.is_empty() {
        app.set_ui_notice_sticky(Some(config_notices.join(" ")));
    }
    if let Err(error) = app.request_queued_session_timeline_query(transport.as_ref()) {
        app.harn_timeline.record_error(error);
    }
    // Started only after the first frame is on screen, so it never competes
    // with startup; it overlaps the trust card and typing instead.
    // The first prompt is not held for it and stops it: Harn caches per
    // module, so that turn reuses whatever the warm has written and compiles
    // only the rest.
    if first_use_warm_allowed {
        render(&app)?;
        app.first_use_warm = burin_tui_app::first_use_warm::FirstUseWarm::start_if_cold();
    }

    // Interactive path: `session/request_permission` routes to the approval
    // modal (vs the responder's `NeedsUi` sentinel).
    loop {
        run_core_with_mode(
            &mut app,
            transport.as_ref(),
            &mut key_rx,
            &mut frames,
            &keymap,
            Arc::clone(&responder),
            true,
            &mut render,
        )
        .await?;

        if !app.restart_harn_requested && app.pending_privacy_edit.is_none() {
            let store_cleanup = app.quit_store_cleanup.take();
            let resume_context = app.session_id.clone().and_then(|id| {
                std::env::args_os()
                    .next()?
                    .into_string()
                    .ok()
                    .map(|executable| (app.project_root.clone(), id, executable))
            });
            let exit_work = async {
                let inputs_removed = app.wait_for_session_input_sync(&mut frames).await.is_ok();
                // Discard an unused launch seed after the quitting frame is visible.
                if let Some(cleanup) = store_cleanup {
                    let _ = tokio::task::spawn_blocking(move || cleanup.run()).await;
                }
                let resume = match resume_context {
                    Some((project, id, executable)) => tokio::task::spawn_blocking(move || {
                        resume_command_for_stored_session(
                            &project,
                            &id,
                            &executable,
                            &resume_arguments,
                        )
                    })
                    .await
                    .ok()
                    .flatten(),
                    None => None,
                };
                (inputs_removed, resume)
            };
            let exit = match run_quit_exit(&mut key_rx, QUIT_EXIT_BUDGET, exit_work).await {
                QuitExit::Forced => UiExit::Forced,
                QuitExit::OverBudget => UiExit::Finished {
                    skipped: Some(if app.session_inputs_ready() {
                        "session cleanup or resume lookup did not finish"
                    } else {
                        "the connected agent did not confirm that secrets were removed"
                    }),
                    resume: None,
                },
                QuitExit::Finished((inputs_removed, resume)) => UiExit::Finished {
                    skipped: (!inputs_removed)
                        .then_some("the connected agent did not confirm that secrets were removed"),
                    resume,
                },
            };
            // Leaving for good. A controller that connects after this reads a
            // session it cannot steer, rather than one that looks live because
            // the last thing published was still true when it was written.
            // The record itself goes with the guard; this is for anyone
            // already connected.
            app.finish_session_control();
            return Ok(exit);
        }
        app.restart_harn_requested = false;
        app.restart_after_turn = false;
        let Some(session_id) = app.session_id.clone() else {
            app.set_ui_notice_sticky(Some(
                "Cannot reconnect: no active session is available.".to_string(),
            ));
            continue;
        };

        app.set_ui_notice(Some("Reconnecting your session...".to_string()));
        render(&app)?;
        let changing_privacy = app.pending_privacy_edit.is_some();
        if let Some(edit) = app.pending_privacy_edit.clone() {
            // Stop through the existing turn owner, then require the engine
            // thread itself to quiesce. A detached thread is not a privacy
            // boundary and must not authorize a replacement runtime.
            // Failed approval/cancel delivery does not release engine custody;
            // the owned transport must still prove shutdown before any change.
            let _ = app.interrupt_in_flight(transport.as_ref());
            if transport.stop_for_reconfiguration().is_err() {
                app.set_ui_notice_sticky(Some(
                    "The previous runtime has not stopped. Your new privacy settings are not in effect yet. Retry with /restart-harn.".to_string(),
                ));
                continue;
            }
            use burin_tui_util::privacy_profile::{self, PrivacyProfileEdit};
            let saved = match app.settings_config_path.as_deref() {
                _ if edit == PrivacyProfileEdit::AlreadySaved => Ok(Default::default()),
                Some(path) => privacy_profile::update_at_path(path, |profile| edit.apply(profile)),
                None => privacy_profile::update(|profile| edit.apply(profile)),
            };
            if saved.is_err() {
                // The old runtime is already stopped. Do not resume with an
                // unreadable or unsaved authority, or include decoder values.
                return Err(anyhow::anyhow!(
                    "Could not save privacy settings. The runtime remains stopped."
                ));
            }
            app.pending_privacy_edit = None;
            if app.should_quit {
                // The runtime has positively stopped; ordinary exit can now
                // finish without creating a replacement or detaching it.
                continue;
            }
        }
        drop(frames);
        drop(transport);
        if !app.project_programs_allowed() {
            // What the old engine was still starting when trust went away.
            burin_tui_util::started_programs::end_all();
        }

        let project_root = responder.project_root().to_string_lossy().into_owned();
        let request = StartupSessionRequest::Load { session_id };
        let (next, fallback_notice) = if changing_privacy {
            // A failed restore must not silently replace the conversation
            // after changing its authority. Keep the old runtime stopped.
            (
                start_live_harn_session(
                    &transport_config,
                    responder.as_ref(),
                    &project_root,
                    request,
                )
                .await?,
                None,
            )
        } else {
            start_live_harn_session_resuming(
                &transport_config,
                responder.as_ref(),
                &project_root,
                request,
            )
            .await?
        };
        transport = next.transport;
        app.engine_privacy = next.privacy;
        app.trust_watch = None;
        app.model_children = next.model_children;
        app.workspace_checkpoint_on_new = transport_config.acp.is_none();
        frames = next.frames;
        app.adopt_trusted_folder_keys();
        apply_session_startup(&mut app, next.startup, interactive);
        if let Some(route) = app.model_after_privacy_restart.take() {
            let selector = format!("{}:{}", route.provider, route.model_id);
            if let Err(error) = app.select_model(transport.as_ref(), &selector, &selector) {
                app.set_ui_notice_sticky(Some(error));
            }
        }
        if app.ui.overlay() == burin_tui_state::Overlay::Settings {
            app.open_overlay(burin_tui_state::Overlay::Settings);
        }
        if let Some(notice) = fallback_notice {
            app.remember_session_load_notice(notice);
        } else if app.session_id.is_some() {
            app.set_ui_notice(Some("Session reconnected.".to_string()));
        }
        app.tell_why_reply_was_stopped();
        if let Err(error) = app.request_queued_prompt_delivery(transport.as_ref()) {
            app.set_ui_notice_sticky(Some(format!("Could not send the queued message: {error}")));
        }
        if let Err(error) = app.request_queued_session_timeline_query(transport.as_ref()) {
            app.harn_timeline.record_error(error);
        }
    }
}

fn apply_startup_grounding(app: &mut App, grounding: StartupGrounding) {
    if grounding.user_messages.is_empty() {
        return;
    }
    app.record_startup_diagnostics(
        grounding
            .user_messages
            .into_iter()
            .map(|message| format!("Workspace check: {message}")),
    );
}

/// Harn drops a loopback grant the host cannot provide; say so where the person
/// reads, because commands that need loopback will fail inside the sandbox.
fn apply_sandbox_notices(app: &mut App, notices: Vec<String>) {
    for notice in notices {
        app.record_startup_diagnostics([notice.clone()]);
        app.timeline.push_notice(notice);
    }
}

fn configure_embedded_harn_logging() {
    if let Some(level) = embedded_harn_log_level(
        std::env::var(HARN_LOG_LEVEL_ENV).ok().as_deref(),
        std::env::var(BURIN_TUI_DEBUG_ENV).ok().as_deref(),
        std::env::var(BURIN_TUI_ACP_TRACE_ENV).ok().as_deref(),
    ) {
        std::env::set_var(HARN_LOG_LEVEL_ENV, level);
    }
}

fn embedded_harn_log_level(
    _: Option<&str>,
    debug: Option<&str>,
    trace: Option<&str>,
) -> Option<&'static str> {
    if env_flag_enabled(debug) || env_flag_enabled(trace) {
        return None;
    }
    Some("error")
}

fn env_flag_enabled(value: Option<&str>) -> bool {
    value
        .map(|raw| {
            matches!(
                raw.trim().to_ascii_lowercase().as_str(),
                "1" | "true" | "yes" | "on" | "debug" | "trace"
            )
        })
        .unwrap_or(false)
}

fn render_app(
    terminal: &mut DefaultTerminal,
    app: &App,
    color_profile: burin_tui_render::ColorProfile,
) -> Result<()> {
    terminal.draw(|frame| {
        let render_config = RenderConfig::resolve_with_color_profile(
            false,
            &app.theme,
            app.runtime.mode(),
            app.accessible,
            color_profile,
        )
        .with_density(app.ui.density())
        .with_status_line_detail(app.ui.status_line_detail());
        let _ = view::draw(frame, &app.view(), &render_config);
    })?;
    Ok(())
}

/// Whether a frame failed because its terminal closed. The write's own error
/// says so; asking the descriptor does not, since macOS still calls a closed
/// terminal a terminal.
#[cfg(unix)]
fn terminal_closed(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<std::io::Error>()
        .is_some_and(|error| error.raw_os_error() == Some(libc::EIO))
}

#[cfg(not(unix))]
fn terminal_closed(_: &anyhow::Error) -> bool {
    !std::io::stdout().is_terminal()
}

/// Forward every mapped input, reporting the first send failure so the caller
/// can shut the thread down.
fn send_all(
    key_tx: &mpsc::UnboundedSender<AppInput>,
    inputs: Vec<AppInput>,
) -> Result<(), mpsc::error::SendError<AppInput>> {
    for input in inputs {
        key_tx.send(input)?;
    }
    Ok(())
}

/// Quit when the terminal that owns this session hangs up.
///
/// The input thread cannot see a hangup: crossterm's reader retries a closed
/// terminal's zero-byte and `EIO` reads forever instead of reporting them.
/// Leaving it to SIGHUP's default action fails whenever a launcher started
/// Burin with the signal ignored (`nohup`, some supervisors): the product
/// then outlived its terminal with a core spinning. Handling the signal also
/// replaces an abrupt kill with the ordinary quit, which stands down the turn
/// and every child this session started.
///
/// The signal goes only to programs the terminal controls, so a Burin started
/// without that link also has to look.
#[cfg(unix)]
fn spawn_hangup_watch(key_tx: mpsc::UnboundedSender<AppInput>) {
    use tokio::signal::unix::{signal, SignalKind};
    let Ok(mut hangup) = signal(SignalKind::hangup()) else {
        return;
    };
    // Asked now, because Linux no longer calls a closed terminal one.
    let reads_terminal = std::io::stdin().is_terminal();
    tokio::spawn(async move {
        let mut look = tokio::time::interval(Duration::from_secs(1));
        loop {
            tokio::select! {
                _ = hangup.recv() => break,
                _ = look.tick() => if reads_terminal && input_has_hung_up() { break },
            }
        }
        let _ = key_tx.send(AppInput::TerminalClosed);
    });
}

/// Whether the other end of the terminal Burin reads from has closed.
#[cfg(unix)]
fn input_has_hung_up() -> bool {
    // macOS reports a hangup only when asked for it.
    let mut input = libc::pollfd {
        fd: libc::STDIN_FILENO,
        events: libc::POLLHUP,
        revents: 0,
    };
    // SAFETY: one valid entry, and no waiting.
    unsafe { libc::poll(&mut input, 1, 0) == 1 && input.revents & libc::POLLHUP != 0 }
}

#[cfg(not(unix))]
fn spawn_hangup_watch(_key_tx: mpsc::UnboundedSender<AppInput>) {}

/// Spawn a dedicated OS thread that blocks on `crossterm::event::read()` and
/// forwards key presses onto `key_tx`. Using a thread (not the crossterm async
/// event-stream feature) keeps the dep surface minimal; the loop selects over
/// this channel + the engine frames. The thread exits when the receiver is
/// dropped (send fails) or on a read error.
///
/// What an event *means* belongs to [`TerminalInput`], including the
/// escape-sequence reassembly that keeps a meta-prefixed option+arrow from
/// reading as "cancel, then type `[D`" (`#5722`). This thread only reads, and
/// reports whether more input was already buffered so that mapper can tell a
/// real Escape keypress from a sequence prefix.
fn spawn_input_thread(key_tx: mpsc::UnboundedSender<AppInput>, pause: Arc<AtomicBool>) {
    std::thread::Builder::new()
        .name("burin-tui-input".to_string())
        .spawn(move || {
            let mut terminal_input = TerminalInput::new();
            loop {
                if pause.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(25));
                    continue;
                }
                let ready = match event::poll(Duration::from_millis(50)) {
                    Ok(ready) => ready,
                    Err(_) => break,
                };
                if !ready {
                    // The terminal went quiet, so nothing more is coming to
                    // complete a sequence. Anything held is a real keypress.
                    if send_all(&key_tx, terminal_input.flush()).is_err() {
                        break;
                    }
                    continue;
                }
                let Ok(event) = event::read() else {
                    break;
                };
                // Asked immediately after the read, this says whether the event
                // arrived glued to more input — the signal that separates a
                // pressed Escape from an escape that prefixes a sequence.
                let more_buffered = event::poll(Duration::ZERO).unwrap_or(false);
                if send_all(&key_tx, terminal_input.map(event, more_buffered)).is_err() {
                    break; // loop dropped the receiver — we're shutting down
                }
            }
        })
        .expect("spawn input thread");
    // Flush any buffered stdout so the first frame isn't delayed behind it.
    let _ = std::io::stdout().flush();
}

#[cfg(test)]
#[path = "quit_privacy_tests.rs"]
mod quit_privacy_tests;

#[cfg(test)]
#[path = "privacy_changed_tests.rs"]
mod privacy_changed_tests;

#[cfg(test)]
#[path = "main_tests.rs"]
mod tests;
